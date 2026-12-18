# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'spec_helper'
require_relative '../lib/rocket_live/daily_summary'
require_relative '../lib/daily_trade_report'
require_relative '../lib/daily_report_delivery'

RSpec.describe TradingLogic::RocketLive::DailySummary do
  let(:from_utc) { Time.utc(2026, 12, 17, 16, 0, 0) }
  let(:to_utc) { Time.utc(2026, 12, 18, 16, 0, 0) }
  let(:account_hash) { Digest::SHA256.hexdigest('ACC') }

  it 'summarizes live signals, 24h closed/active trades and integrates into DailyTradeReport' do
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'rocket-once.json')
      sig_path = File.join(dir, 'rocket_live_signals.jsonl')

      state_payload = {
        'version' => 1,
        'account' => account_hash,
        'phase' => 'selling',
        'armed_at' => '2026-12-18T06:00:00Z',
        'ticker' => 'VKCO',
        'figi' => 'FIGI_VKCO',
        'lot' => 1,
        'lots' => 2,
        'remaining' => 2,
        'limit' => '236.35',
        'cost' => '474.12',
        'fill' => '236.35',
        'target' => '238.25',
        'submitted_at' => '2026-12-18T10:00:00Z',
        'history' => [
          {
            'phase' => 'closed', 'ticker' => 'SBER', 'figi' => 'FIGI_SBER',
            'lot' => 1, 'lots' => 1, 'cost' => '250.75', 'fill' => '250',
            'target' => '252', 'exit_price' => '252',
            'submitted_at' => '2026-12-17T10:00:00Z', 'closed_at' => '2026-12-18T08:00:00Z'
          }
        ]
      }
      File.write(state_path, JSON.generate(state_payload))
      File.write(sig_path, [
        JSON.generate(mode: 'market_signal', variant: 'sensitive', recorded_at: '2026-12-18T10:00:00Z',
                      eligible_for_attempt: true, skip_reason: nil),
        JSON.generate(mode: 'market_signal', variant: 'sensitive', recorded_at: '2026-12-18T11:00:00Z',
                      eligible_for_attempt: false, skip_reason: 'spread_too_wide'),
        JSON.generate(mode: 'virtual_simulation', variant: 'sensitive', recorded_at: '2026-12-18T11:05:00Z',
                      eligible_for_attempt: true, skip_reason: nil)
      ].join("\n"))

      operations = double('operations')
      instruments = double('instruments')
      market_data = double('market_data')
      users = double('users')
      client = double('client', grpc_operations: operations, grpc_instruments: instruments,
                                grpc_market_data: market_data, grpc_users: users)
      allow(users).to receive(:accounts).and_return(OpenStruct.new(accounts: [OpenStruct.new(id: 'ACC')]))
      allow(operations).to receive(:operations_by_cursor).and_return(OpenStruct.new(items: [], has_next: false))
      allow(operations).to receive(:portfolio).and_return(nil)
      allow(client).to receive(:positions).and_return(nil)
      allow(instruments).to receive(:indicatives).and_return([])
      allow(market_data).to receive(:last_prices).with(figis: ['FIGI_VKCO']).and_return(
        OpenStruct.new(last_prices: [OpenStruct.new(figi: 'FIGI_VKCO', price: OpenStruct.new(units: 240, nano: 0))])
      )

      report = TradingLogic::DailyTradeReport.new(
        client: client, now: Time.utc(2026, 12, 18, 16, 5),
        rocket_live_state_path: state_path, rocket_live_signal_log_path: sig_path
      )
      result = report.build

      expect(result[:aggregates][:buys_count]).to eq(0)
      expect(result[:rocket_live][:ok]).to be(true)
      expect(result[:rocket_live][:signals_24h]).to eq(2)
      expect(result[:rocket_live][:eligible_signals_24h]).to eq(1)
      expect(result[:rocket_live][:buys_24h]).to eq(1)
      expect(result[:rocket_live][:sells_24h]).to eq(1)

      expect(result[:text]).to include('🚀 Ракета (боевая, sensitive до 500 ₽/день, пн–пт):')
      expect(result[:text]).to include('За 24ч: сигналов 2 (подход. 1) | покупок 1 / продаж 1 (оценка +0.49 ₽, учтены в сделках выше)')
      expect(result[:text]).to include('Позиция: VKCO ×2л, вход 236.35, цель 238.25, себест. 474.12 ₽, нереал. +4.44 ₽')
      expect(result[:text]).to include('всего закрыто: 1 (оценка +0.49 ₽)')

      # Historical REPORT_DAY omits live status line
      historical = report.build('2026-12-17')
      expect(historical[:rocket_live][:current]).to be(false)
      expect(historical[:text]).not_to include('Позиция:')

      # JSONL archive stores rocket_live
      delivery = TradingLogic::DailyReportDelivery.new(
        state_path: File.join(dir, 'delivery.json'),
        archive_dir: File.join(dir, 'archive'),
        sender: ->(**) { true }
      )
      delivery.deliver(result, bot_token: 't', chat_id: 'c')
      archived = JSON.parse(File.read(File.join(dir, 'archive', '2026-12.jsonl')).lines.last)
      expect(archived['rocket_live']['signals_24h']).to eq(2)
    end
  end

  it 'returns nil when live state file does not exist and degrades gracefully on corrupted state' do
    Dir.mktmpdir do |dir|
      expect(described_class.new(state_path: File.join(dir, 'missing.json')).build(from: from_utc, to: to_utc)).to be_nil

      broken = File.join(dir, 'broken.json')
      File.write(broken, '{corrupt')
      res = described_class.new(state_path: broken).build(from: from_utc, to: to_utc)
      expect(res).to eq({ ok: false, reason: :state_unavailable })
      expect(described_class.format(res).join("\n")).to include('н/д (состояние недоступно)')
    end
  end
end
