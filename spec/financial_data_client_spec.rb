# frozen_string_literal: true

require 'tmpdir'
require_relative '../lib/financial_data_client'

RSpec.describe TradingLogic::FinancialDataClient do
  around do |example|
    Dir.mktmpdir do |directory|
      @quota_path = File.join(directory, 'quota.json')
      example.run
    end
  end

  let(:now) { (4 * 86_400) - 60 }
  let(:quota_class) { described_class::RequestQuota }
  let(:quota) { quota_class.new(path: @quota_path, clock: -> { now }) }
  let(:quota_exceeded) { described_class::QuotaExceeded }
  let(:quota_unavailable) { described_class::QuotaUnavailable }

  def write_quota(count, pending: false)
    File.write(@quota_path, JSON.generate(finished_at: Array.new(count, now), pending: pending))
  end

  def quota_state
    JSON.parse(File.read(@quota_path))
  end

  it 'blocks attempt 301 after restart and midnight until a full 24 hours have passed' do
    write_quota(299)
    expect(quota.with_request { :sent }).to eq(:sent)

    after_midnight = quota_class.new(path: @quota_path, clock: -> { now + 120 })
    expect { after_midnight.with_request { raise 'unexpected request' } }.to raise_error(quota_exceeded)

    next_day = quota_class.new(path: @quota_path, clock: -> { now + 86_401 })
    expect(next_day.with_request { :sent }).to eq(:sent)
    expect(quota_state.fetch('finished_at').size).to eq(1)
  end

  it 'allows only one concurrent process to take the last slot' do
    write_quota(299)
    workers = Array.new(6) do
      fork do
        quota.with_request { :sent }
        exit! 0
      rescue quota_exceeded
        exit! 1
      end
    end

    statuses = workers.map { |pid| Process.wait2(pid).last.exitstatus }
    expect(statuses.sort).to eq([0, 1, 1, 1, 1, 1])
    expect(quota_state.fetch('finished_at').size).to eq(300)
  end

  it 'preserves the cap when uptime resets after reboot' do
    write_quota(300)
    after_reboot = quota_class.new(path: @quota_path, clock: -> { 5 })
    expect { after_reboot.with_request { raise 'unexpected request' } }.to raise_error(quota_exceeded)
    expect(quota_state.fetch('finished_at').uniq).to eq([5])

    next_day = quota_class.new(path: @quota_path, clock: -> { 86_406 })
    expect(next_day.with_request { :sent }).to eq(:sent)
  end

  it 'counts a request left pending by a stopped process' do
    write_quota(299)
    worker = fork { quota.with_request { exit! 0 } }
    expect(Process.wait2(worker).last).to be_success
    expect(quota_state.fetch('pending')).to be(true)

    expect { quota.with_request { raise 'unexpected request' } }.to raise_error(quota_exceeded)
    expect(quota_state).to eq('finished_at' => Array.new(300, now), 'pending' => false)
  end

  it 'blocks requests when initialized state is corrupt or missing' do
    quota.with_request { :sent }
    File.write(@quota_path, '{"finished_at":[]}')
    expect { quota.with_request { raise 'unexpected request' } }.to raise_error(quota_unavailable)

    File.unlink(@quota_path)
    expect { quota.with_request { raise 'unexpected request' } }.to raise_error(quota_unavailable)
  end

  it 'charges a network failure once, disables retries and blocks subsequent HTTP calls at the cap' do
    write_quota(299)
    key = 'private-test-key'
    http = Net::HTTP.new('financialdata.net', 443)
    allow(Net::HTTP).to receive(:new).with('financialdata.net', 443).and_return(http)
    allow(http).to receive(:start).and_yield(http)
    expect(http).to receive(:get).with("/api/v1/commodity-prices?identifier=BZ&key=#{key}").once
                                 .and_raise(Net::ReadTimeout.new(key))
    client = described_class.new(api_key: key, quota: quota)

    expect { client.commodity_prices('BZ') }.to raise_error(described_class::Unavailable) do |error|
      expect(error.message).not_to include(key)
      expect(error.cause).to be_nil
    end
    expect(http.max_retries).to eq(0)
    expect { client.commodity_symbols }.to raise_error(quota_exceeded)
  end
end
