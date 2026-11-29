# frozen_string_literal: true

require 'json'
require 'net/http'
require 'tempfile'
require 'uri'

module TradingLogic
  class FinancialDataClient
    BASE_URL = 'https://financialdata.net/api/v1/'

    class Unavailable < StandardError; end
    class QuotaExceeded < Unavailable; end
    class QuotaUnavailable < Unavailable; end

    class RequestQuota
      MAX_REQUESTS = 300
      WINDOW_SECONDS = 24 * 60 * 60
      STATE_PATH = File.expand_path('../.financial_data_quota.json', __dir__).freeze
      CLOCK_ID = defined?(Process::CLOCK_BOOTTIME) ? Process::CLOCK_BOOTTIME : Process::CLOCK_MONOTONIC

      def initialize(path: STATE_PATH, clock: -> { Process.clock_gettime(CLOCK_ID, :second) })
        @path = path
        @clock = clock
      end

      def with_request
        File.open("#{@path}.lock", File::RDWR | File::CREAT, 0o600) do |lock|
          raise QuotaUnavailable, 'Could not lock Financial Data quota state' unless lock.flock(File::LOCK_EX)

          initialize_state(lock) if lock.stat.zero?
          state = read_state
          now = @clock.call
          timestamps = active_requests(state, now)

          raise QuotaExceeded, 'Financial Data quota exhausted (300 requests in 24 hours)' if timestamps.size >= MAX_REQUESTS

          write_state(timestamps, pending: true)
          begin
            yield
          ensure
            # Keep the slot for a full window after the attempt, including failed attempts.
            timestamps << @clock.call
            write_state(timestamps, pending: false)
          end
        end
      rescue SystemCallError, IOError => e
        raise QuotaUnavailable.new("Financial Data quota state unavailable (#{e.class})"), cause: nil
      end

      private

      def active_requests(state, now)
        timestamps = state.fetch('finished_at')
        clock_reset = timestamps.any? { |time| time > now }
        timestamps = if clock_reset
                       # A reboot may reset uptime. Retain the earlier attempts for a full window.
                       Array.new(timestamps.size, now)
                     else
                       timestamps.select { |time| time >= now - WINDOW_SECONDS }
                     end

        pending = state.fetch('pending')
        # A stopped process may have sent its request. Count it from recovery time.
        timestamps << now if pending
        write_state(timestamps, pending: false) if pending || clock_reset
        timestamps
      end

      def initialize_state(lock)
        write_state([], pending: false) unless File.exist?(@path)
        lock.write('1')
        lock.flush
        lock.fsync
      end

      def read_state
        state = JSON.parse(File.read(@path))
        timestamps = state['finished_at'] if state.is_a?(Hash)
        pending = state['pending'] if state.is_a?(Hash)
        if timestamps.is_a?(Array) && timestamps.all? { |time| time.is_a?(Integer) && time >= 0 } &&
           [true, false].include?(pending) && timestamps.size + (pending ? 1 : 0) <= MAX_REQUESTS
          return state
        end

        raise QuotaUnavailable, 'Invalid Financial Data quota state'
      rescue JSON::ParserError
        raise QuotaUnavailable.new('Invalid Financial Data quota state'), cause: nil
      end

      def write_state(timestamps, pending:)
        directory = File.dirname(@path)
        Tempfile.create('.financial_data_quota-', directory) do |file|
          file.write(JSON.generate(finished_at: timestamps, pending: pending))
          file.flush
          file.fsync
          File.rename(file.path, @path)
          File.open(directory, &:fsync)
        end
      end
    end

    def initialize(api_key: ENV.fetch('FINANCIAL_DATA_API_KEY', nil), quota: RequestQuota.new)
      @api_key = api_key.to_s.strip
      raise Unavailable, 'Set FINANCIAL_DATA_API_KEY' if @api_key.empty?

      @quota = quota
    end

    def commodity_symbols
      get('commodity-symbols')
    end

    def commodity_prices(symbol)
      get('commodity-prices', identifier: symbol)
    end

    private

    def get(endpoint, **params)
      uri = URI.join(BASE_URL, endpoint)
      uri.query = URI.encode_www_form(params.merge(key: @api_key))
      response = @quota.with_request { http_get(uri) }
      raise Unavailable, "#{endpoint} HTTP #{response.code}" unless response.is_a?(Net::HTTPSuccess)

      rows = JSON.parse(response.body)
      return rows if rows.is_a?(Array) && rows.all?(Hash)

      raise Unavailable, "#{endpoint} returned an unexpected JSON response"
    rescue JSON::ParserError
      raise Unavailable.new("#{endpoint} returned invalid JSON"), cause: nil
    end

    def http_get(uri)
      http = Net::HTTP.new(uri.host, uri.port)
      http.use_ssl = true
      http.open_timeout = 5
      http.read_timeout = 10
      http.max_retries = 0
      http.start { |connection| connection.get(uri.request_uri) }
    rescue SocketError, SystemCallError, IOError, Timeout::Error, OpenSSL::SSL::SSLError, Net::ProtocolError => e
      raise Unavailable.new("Financial Data request failed (#{e.class})"), cause: nil
    end
  end
end
