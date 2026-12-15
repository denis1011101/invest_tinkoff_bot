# frozen_string_literal: true

require 'time'
require_relative '../strategy_helpers'
require_relative '../utils'
require_relative 'clock'
require_relative 'money'

module TradingLogic
  module Rocket
    Candle = Struct.new(:time, :open, :high, :low, :close, :volume, :complete, keyword_init: true)
    BookLevel = Struct.new(:price, :quantity, keyword_init: true)
    OrderBook = Struct.new(
      :figi, :bids, :asks, :last_price, :limit_up, :limit_down, :orderbook_ts, :last_price_ts,
      keyword_init: true
    )
    InstrumentInfo = Struct.new(
      :ticker, :figi, :uid, :lot, :currency, :class_code, :exchange, :min_price_increment,
      :api_trade_available, :buy_available, :sell_available, :trading_status,
      keyword_init: true
    )

    # Адаптер рыночных данных только на чтение.
    # Никогда не обращается к ордерам, счетам и операциям брокера (grpc_orders/post_order и т.д.).
    class MarketData
      MAX_1M_CHUNK_SEC = 23 * 3600
      DEFAULT_BATCH_SIZE = 200

      def initialize(client, logger: nil)
        @client = client
        @logger = logger
        @instrument_cache = {}
      end

      # Пакетные котировки по FIGI — экономит запросы на весь универсум.
      def last_prices(figis, batch_size: DEFAULT_BATCH_SIZE)
        result = {}
        Array(figis).map(&:to_s).reject(&:empty?).uniq.each_slice(batch_size) do |slice|
          resp = @client.grpc_market_data.last_prices(figis: slice)
          entries = resp.respond_to?(:last_prices) ? Array(resp.last_prices) : []
          entries.each do |lp|
            figi = field(lp, :figi).to_s
            price = Money.to_r(field(lp, :price))
            next if figi.empty? || !price&.positive?

            result[figi] = { price: price, time: Utils.timestamp_to_utc(field(lp, :time)) }
          end
        rescue StandardError => e
          @logger&.warn("Rocket::MarketData.last_prices error: #{e.class}: #{e.message}")
        end
        result
      end

      # Минутные свечи с разбиением длинных диапазонов (лимит API на 1-м свечи — 1 сутки).
      def candles_1m(figi:, from:, to:)
        candles_1m_result(figi: figi, from: from, to: to)[:candles]
      end

      # Возвращает статус чтения свечей и границу safe_checked_until, чтобы при сбое API
      # сопровождение позиций не сдвигало last_exit_checked_at вперёд и не пропускало выходы.
      def candles_1m_result(figi:, from:, to:)
        return { ok: true, candles: [], safe_checked_until: to.utc } if figi.to_s.empty? || to <= from

        by_time = {}
        cursor = from.utc
        end_time = to.utc
        all_ok = true
        safe_until = nil

        while cursor < end_time
          chunk_to = [cursor + MAX_1M_CHUNK_SEC, end_time].min
          if Clock.session_possible?(cursor, chunk_to)
            chunk = fetch_candle_chunk(figi, cursor, chunk_to)
            chunk[:candles].each { |candle| by_time[candle.time] = candle }
            if chunk[:ok]
              safe_until = chunk_to if all_ok
            else
              all_ok = false
            end
          elsif all_ok
            safe_until = chunk_to
          end
          cursor = chunk_to
        end
        { ok: all_ok, candles: by_time.values.sort_by(&:time), safe_checked_until: safe_until }
      end

      # Стакан: поддерживает gRPC (если доступен в обёртке) и REST InvestTinkoff::V2::Client#order_book.
      def order_book(figi:, depth: 10)
        raw = fetch_raw_order_book(figi, depth)
        return nil unless raw

        normalize_order_book(raw, figi: figi)
      rescue StandardError => e
        @logger&.warn("Rocket::MarketData.order_book(#{figi}) error: #{e.class}: #{e.message}")
        nil
      end

      # Метаданные инструмента (шаг цены, лот, площадка, актуальный trading_status), с кэшем на прогон.
      def instrument_info(ticker:, class_code: 'TQBR')
        key = [ticker.to_s.upcase, class_code.to_s.upcase]
        return @instrument_cache[key] if @instrument_cache.key?(key)

        resp = @client.grpc_instruments.share_by_ticker(ticker: key[0], class_code: key[1])
        share = resp.respond_to?(:instrument) ? resp.instrument : nil
        @instrument_cache[key] = share ? normalize_instrument(share) : nil
      rescue StandardError => e
        @logger&.warn("Rocket::MarketData.instrument_info(#{ticker}) error: #{e.class}: #{e.message}")
        @instrument_cache[key] = nil
      end

      def tradable_instrument?(info)
        return false unless info
        return false unless info.class_code.to_s.upcase == Universe::REQUIRED_CLASS_CODE
        return false unless info.currency.to_s.downcase == Universe::REQUIRED_CURRENCY
        return false unless info.api_trade_available && info.buy_available && info.sell_available
        return false unless info.trading_status.to_s.upcase.include?('NORMAL_TRADING')
        return false unless info.lot.to_i.positive? && info.min_price_increment&.positive?

        !info.figi.to_s.empty?
      end

      def session_open?(exchange:, now:, cache_path: nil)
        StrategyHelpers.buy_session_status(
          @client, exchange: exchange, now: now, cache_path: cache_path, logger: @logger
        )
      end

      private

      def fetch_candle_chunk(figi, from, to)
        resp = @client.grpc_market_data.candles(
          figi: figi, from: from, to: to, interval: candle_interval_1_min
        )
        return { ok: false, candles: [] } unless resp.respond_to?(:candles)

        { ok: true, candles: Array(resp.candles).filter_map { |c| normalize_candle(c) } }
      rescue StandardError => e
        @logger&.warn("Rocket::MarketData.candles_1m(#{figi}) error: #{e.class}: #{e.message}")
        { ok: false, candles: [] }
      end

      def candle_interval_1_min
        enum = ::Tinkoff::Public::Invest::Api::Contract::V1::CandleInterval
        return enum::CANDLE_INTERVAL_1_MIN if enum.const_defined?(:CANDLE_INTERVAL_1_MIN)

        1
      rescue NameError
        1
      end

      def normalize_candle(raw)
        time = Utils.timestamp_to_utc(field(raw, :time))
        close = Money.to_r(field(raw, :close))
        high = Money.to_r(field(raw, :high))
        low = Money.to_r(field(raw, :low))
        open = Money.to_r(field(raw, :open))
        return nil unless time && close&.positive? && high&.positive?

        complete = field(raw, :is_complete, :isComplete)
        Candle.new(
          time: time,
          open: open || close,
          high: high,
          low: low || close,
          close: close,
          volume: field(raw, :volume).to_i,
          complete: complete == true
        )
      end

      def fetch_raw_order_book(figi, depth)
        if @client.respond_to?(:grpc_market_data) && @client.grpc_market_data.respond_to?(:order_book)
          return @client.grpc_market_data.order_book(instrument_id: figi, depth: depth)
        end
        return nil unless @client.respond_to?(:order_book)

        resp = @client.order_book(figi: figi, depth: depth)
        return nil if resp.respond_to?(:success?) && !resp.success?

        resp.respond_to?(:payload) ? resp.payload : resp
      end

      def normalize_order_book(raw, figi:)
        bids = normalize_levels(field(raw, :bids)).sort_by(&:price).reverse
        asks = normalize_levels(field(raw, :asks)).sort_by(&:price)
        OrderBook.new(
          figi: field(raw, :figi) || figi,
          bids: bids,
          asks: asks,
          last_price: Money.to_r(field(raw, :last_price, :lastPrice)),
          limit_up: Money.to_r(field(raw, :limit_up, :limitUp)),
          limit_down: Money.to_r(field(raw, :limit_down, :limitDown)),
          orderbook_ts: Utils.timestamp_to_utc(field(raw, :orderbook_ts, :orderbookTs)),
          last_price_ts: Utils.timestamp_to_utc(field(raw, :last_price_ts, :lastPriceTs))
        )
      end

      def normalize_levels(raw_levels)
        Array(raw_levels).filter_map do |lvl|
          price = Money.to_r(field(lvl, :price))
          qty = field(lvl, :quantity).to_i
          next unless price&.positive? && qty.positive?

          BookLevel.new(price: price, quantity: qty)
        end
      end

      def normalize_instrument(share)
        InstrumentInfo.new(
          ticker: field(share, :ticker).to_s.upcase,
          figi: field(share, :figi).to_s,
          uid: field(share, :uid),
          lot: field(share, :lot).to_i,
          currency: field(share, :currency).to_s.downcase,
          class_code: field(share, :class_code).to_s.upcase,
          exchange: field(share, :exchange).to_s,
          min_price_increment: Money.to_r(field(share, :min_price_increment, :minPriceIncrement)),
          api_trade_available: field(share, :api_trade_available_flag, :apiTradeAvailableFlag) == true,
          buy_available: field(share, :buy_available_flag, :buyAvailableFlag) == true,
          sell_available: field(share, :sell_available_flag, :sellAvailableFlag) == true,
          trading_status: field(share, :trading_status, :tradingStatus).to_s
        )
      end

      def field(object, *names)
        names.each do |name|
          if object.is_a?(Hash)
            return object[name.to_s] if object.key?(name.to_s)
            return object[name.to_sym] if object.key?(name.to_sym)
          elsif object.respond_to?(name)
            return object.public_send(name)
          end
        end
        nil
      end
    end
  end
end
