# frozen_string_literal: true

require 'json'
require 'time'
require_relative '../market_cache'
require_relative '../moex_iss'
require_relative 'money'

module TradingLogic
  module Rocket
    # Универсум симуляции: только рублёвые акции TQBR актуального IMOEX из пересечения
    # существующих кэшей (market_instruments_cache.json ∩ moex_index_cache.json).
    # Никаких жёстко заданных списков тикеров; при устаревших или битых кэшах fail-closed.
    module Universe
      EXPECTED_INDEX = 'IMOEX'
      REQUIRED_CLASS_CODE = 'TQBR'
      REQUIRED_CURRENCY = 'rub'
      MAX_FUTURE_SKEW_SEC = 300

      module_function

      def load(market_cache_path: MarketCache::CACHE_PATH,
               moex_index_cache_path: MoexISS::CACHE_PATH,
               max_age_hours: 72,
               now: Time.now.utc)
        market_res = read_fresh_cache(market_cache_path, max_age_hours: max_age_hours, now: now, label: 'market_cache')
        return market_res unless market_res[:ok]

        moex_res = read_fresh_cache(moex_index_cache_path, max_age_hours: max_age_hours, now: now, label: 'moex_cache')
        return moex_res unless moex_res[:ok]

        index_name = moex_res[:data]['index'].to_s.strip.upcase
        return fail_result(:unexpected_index, index: index_name, expected: EXPECTED_INDEX) if !index_name.empty? && index_name != EXPECTED_INDEX

        index_tickers = extract_index_tickers(moex_res[:data])
        return fail_result(:empty_moex_index) if index_tickers.empty?

        instruments = build_intersection(market_res[:data], index_tickers)
        return fail_result(:empty_intersection) if instruments.empty?

        {
          ok: true,
          instruments: instruments,
          market_updated_at: market_res[:updated_at],
          moex_updated_at: moex_res[:updated_at]
        }
      end

      def read_fresh_cache(path, max_age_hours:, now:, label:)
        return fail_result(:"#{label}_missing", path: path) unless File.exist?(path)

        data = JSON.parse(File.read(path))
        return fail_result(:"#{label}_invalid", path: path) unless data.is_a?(Hash) && data['instruments'].is_a?(Array)

        updated_at = parse_updated_at(data)
        return fail_result(:"#{label}_missing_updated_at", path: path) unless updated_at

        age_sec = now.utc - updated_at.utc
        max_age_sec = max_age_hours.to_f * 3600
        if age_sec > max_age_sec || age_sec < -MAX_FUTURE_SKEW_SEC
          return fail_result(
            :"#{label}_stale",
            path: path,
            updated_at: updated_at.utc.iso8601,
            age_hours: (age_sec / 3600.0).round(2),
            max_age_hours: max_age_hours
          )
        end

        { ok: true, data: data, updated_at: updated_at.utc }
      rescue JSON::ParserError, SystemCallError, IOError => e
        fail_result(:"#{label}_unreadable", path: path, error: "#{e.class}: #{e.message}")
      end

      def parse_updated_at(data)
        raw = data['updated_at'] || data['updatedAt']
        return nil if raw.to_s.strip.empty?

        Time.parse(raw.to_s).utc
      rescue ArgumentError
        nil
      end

      def extract_index_tickers(data)
        Array(data['instruments']).each_with_object({}) do |row, set|
          next unless row.is_a?(Hash)

          ticker = (row['secid'] || row['seccode'] || row['ticker'] || row['secname']).to_s.strip.upcase
          set[ticker] = true unless ticker.empty?
        end
      end

      def build_intersection(market_data, index_tickers)
        seen_figis = {}
        Array(market_data['instruments']).filter_map do |row|
          next unless row.is_a?(Hash)

          item = normalize_market_row(row)
          next unless item && index_tickers[item[:ticker]]
          next if seen_figis[item[:figi]]

          seen_figis[item[:figi]] = true
          item
        end
      end

      def normalize_market_row(row)
        ticker = row['ticker'].to_s.strip.upcase
        figi = row['figi'].to_s.strip
        class_code = row['class_code'].to_s.strip.upcase
        currency = row['currency'].to_s.strip.downcase
        lot = row['lot'].to_i
        price = Money.to_r(row['price'])

        return nil if ticker.empty? || figi.empty?
        return nil unless class_code == REQUIRED_CLASS_CODE && currency == REQUIRED_CURRENCY
        return nil unless lot.positive? && price&.positive?
        return nil unless row['api_trade_available_flag'] == true && row['buy_available_flag'] == true
        return nil unless row['sell_available_flag'] == true

        {
          ticker: ticker,
          figi: figi,
          uid: row['uid'],
          class_code: class_code,
          currency: currency,
          lot: lot,
          cached_price: price,
          trading_status: row['trading_status'].to_s
        }
      end

      def fail_result(reason, **details)
        { ok: false, reason: reason.to_s, instruments: [] }.merge(details)
      end

      private_class_method :read_fresh_cache, :parse_updated_at, :extract_index_tickers,
                           :build_intersection, :normalize_market_row, :fail_result
    end
  end
end
