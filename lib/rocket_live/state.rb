# frozen_string_literal: true

require 'json'
require 'fileutils'
require 'securerandom'
require 'time'
require 'digest'

module TradingLogic
  module RocketLive
    # The cron runner and live worker both hold /tmp/current_strategy.lock.
    # An absent ledger never authorizes an order. Only explicit arming creates it.
    class State
      PATH = '/var/lib/invest_tinkoff_bot/rocket-once.json'
      PHASES = %w[armed buying holding selling closed unfilled].freeze

      def initialize(path = PATH)
        @path = path
      end

      def read
        data = JSON.parse(File.read(@path))
        raise 'Invalid Rocket ledger' unless data.fetch('version') == 1 && PHASES.include?(data.fetch('phase'))
        raise 'Invalid account binding' unless data.fetch('account').match?(/\A[0-9a-f]{64}\z/)

        Time.iso8601(data.fetch('armed_at'))
        unless data['phase'] == 'armed'
          raise 'Missing instrument' if data.fetch('figi').empty?
          raise 'Invalid reservation' unless Rational(data.fetch('cost')).between?(0.01r, 500)
        end
        data
      end

      def arm!(account_id, now)
        raise 'Missing account' if account_id.to_s.empty?

        data = { 'version' => 1, 'account' => Digest::SHA256.hexdigest(account_id),
                 'phase' => 'armed', 'armed_at' => now.utc.iso8601(6) }
        FileUtils.mkdir_p(File.dirname(@path), mode: 0o700)
        atomic_write(data) { |tmp| File.link(tmp, @path) }
        data
      end

      def save!(data)
        raise 'Cannot rearm' if data.fetch('phase') == 'armed'

        atomic_write(data) { |tmp| File.rename(tmp, @path) }
      end

      private

      def atomic_write(data)
        tmp = "#{@path}.#{SecureRandom.hex(10)}"
        File.open(tmp, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.puts JSON.generate(data)
          file.flush
          file.fsync
        end
        yield tmp
        File.open(File.dirname(@path), File::RDONLY, &:fsync)
      ensure
        FileUtils.rm_f(tmp) if tmp
      end
    end

    # Snapshot for one invocation of the ordinary strategy (under the shared lock).
    module Guard
      module_function

      def load!(store = State.new)
        @trade = store.read
      rescue Errno::ENOENT
        @trade = nil
      end

      def reserved?(figi)
        @trade && %w[buying holding selling].include?(@trade['phase']) && @trade.fetch('figi') == figi
      end

      def daily_reserve(day)
        return 0 unless @trade && @trade['buy_day'] == day && @trade['phase'] != 'unfilled'

        Rational(@trade.fetch('cost')).to_f
      end
    end
  end
end
