# frozen_string_literal: true

require_relative '../rocket'
require_relative 'state'

module TradingLogic
  module RocketLive
    class Entry
      SIGNAL_AGE = 55
      BUDGET = 500
      MAIN_STATE = File.expand_path('../../tmp/strategy_state.json', __dir__)
      Helpers = TradingLogic::StrategyHelpers
      Money = Rocket::Money

      def self.fresh?(row, trade, now)
        return false unless row['mode'] == 'market_signal' && row['variant'] == 'sensitive'
        return false unless row['eligible_for_attempt'] == true && row['skip_reason'].nil?

        at = Time.iso8601(row.fetch('recorded_at'))
        armed = Time.iso8601(trade.fetch('armed_at'))
        close = Time.iso8601(row.fetch('candle_time')) + 60
        at > armed && close > armed && (now - at).between?(0, SIGNAL_AGE) && (now - close).between?(0, 60)
      end

      def initialize(broker, id, market, clock: -> { Time.now.utc })
        @broker = broker
        @id = id
        @market = market
        @clock = clock
        @config = Rocket::Config.new
        @variant = @config.variants.find { |v| v.key == 'sensitive' }
      end

      def prepare(row, trade)
        return unless self.class.fresh?(row, trade, @clock.call)
        return unless ENV['AUTO_CONFIRM'] == '1' && ENV.fetch('SHADOW_BUYS', '0') == '0'

        ticker = row.fetch('ticker')
        figi = row.fetch('figi')
        item = Rocket::Universe.load.fetch(:instruments).find { |i| i[:ticker] == ticker && i[:figi] == figi }
        return unless item

        info = @market.instrument_info(ticker: ticker)
        return unless @market.tradable_instrument?(info) && info.figi == figi && info.ticker == ticker && info.lot == item[:lot]
        return unless @market.session_open?(exchange: info.exchange, now: @clock.call)[:open]

        metrics = check_signal(row)
        return unless metrics

        positions = Helpers.load_positions_snapshot(@broker, @id)
        plan = buy_plan(info, metrics, positions: positions)
        return unless plan

        amount = estimated_cost(info, plan)
        return unless amount && within_limits?(info, plan, amount, positions: positions)
        return unless @broker.cash_lots(@id, figi, plan[:limit_buy_price]) >= plan[:lots]
        return unless self.class.fresh?(row, trade, @clock.call) && valid_book(info, metrics, plan)

        { 'ticker' => ticker, 'figi' => figi, 'lot' => info.lot, 'tick' => Money.dump(info.min_price_increment),
          'limit' => Money.dump(plan[:limit_buy_price]), 'lots' => plan[:lots], 'remaining' => plan[:lots],
          'cost' => Money.dump(amount), 'signal' => row['recorded_at'] }
      end

      private

      def check_signal(row)
        now = @clock.call
        return unless Rocket::Clock.in_session?(now) && (1..5).cover?(Rocket::Clock.msk(now).wday)

        res = @market.candles_1m_result(figi: row.fetch('figi'), from: now - (80 * 60), to: now)
        return unless res[:ok]

        m = Rocket::Model.evaluate_signal(candles: res[:candles], now: now, config: @config)
        return unless m[:ok] && m[:candle_time] == Time.iso8601(row.fetch('candle_time'))
        return unless m[:growth] >= @variant.growth && m[:volume_multiple] >= @variant.volume

        m
      end

      def valid_book(info, metrics, plan = nil)
        book = @market.order_book(figi: info.figi, depth: @config.book_depth)
        return unless book && book.figi == info.figi
        return unless Rocket::Model.validate_order_book(book: book, signal_close: metrics[:signal_close], now: @clock.call, config: @config)[:ok]
        return if plan && (book.asks.first.price > plan[:limit_buy_price] || book.asks.first.quantity < plan[:lots])

        book
      end

      def available_budget(positions)
        return nil unless positions

        free_rub = Money.to_r(Helpers.available_currency_amount(positions, currency: 'rub'))
        return nil unless free_rub&.positive?

        raw_buf = Money.to_r(ENV.fetch('BUY_CASH_BUFFER_RATE', '0.01'))
        buffer = raw_buf&.positive? ? raw_buf : 0r
        cash_cap = Money.floor_to_tick(free_rub / (1r + buffer), Money::KOPECK)
        max_lot_rub = Money.to_r(ENV.fetch('MAX_LOT_RUB', BUDGET.to_s)) || BUDGET
        [BUDGET, max_lot_rub, cash_cap].min
      rescue StandardError
        nil
      end

      def buy_plan(info, metrics, positions: nil)
        budget = available_budget(positions)
        return unless budget&.positive?

        book = valid_book(info, metrics)
        return unless book

        plan = Rocket::Model.plan_buy_order(book: book, lot_size: info.lot, tick: info.min_price_increment,
                                            variant: @variant, remaining_ceiling: budget, config: @config)
        plan if plan[:ok]
      end

      def estimated_cost(info, plan)
        gross, fee, total = @broker.estimate(@id, info.figi, plan[:lots], plan[:limit_buy_price])
        return unless gross == plan[:reserved_gross] && fee&.positive? && total >= gross

        amount = [plan[:reserved_cost], gross + fee, total].max
        max_lots = Integer(ENV.fetch('MAX_LOT_COUNT', '0'))
        return if max_lots.positive? && plan[:lots] > max_lots
        return unless amount <= [BUDGET, Rational(ENV.fetch('MAX_LOT_RUB', '500'))].min
        return unless plan[:expected_net_pnl] > 2 * (amount - plan[:reserved_cost])

        amount
      end

      def within_limits?(info, plan, amount, positions: nil)
        state = JSON.parse(File.read(MAIN_STATE))
        return false unless main_allows?(state, info, amount)
        return false unless @broker.clear_orders?(@id, info.figi) && @broker.available_shares(@id, info.figi).zero?

        portfolio = Helpers.load_portfolio_snapshot(@broker, @id)
        return false unless portfolio&.positions&.none? { |p| p.figi == info.figi }

        positions ||= Helpers.load_positions_snapshot(@broker, @id)
        return false unless Helpers.cash_sufficient_for_buy?(@broker, @id, planned_buy_value: amount, positions: positions)

        shares = Money.to_r(portfolio.total_amount_shares)
        total = Money.to_r(portfolio.total_amount_portfolio)
        return false unless shares && shares >= 0 && total&.positive?

        max_shares = [0.9r, Rational(ENV.fetch('MAX_SHARES_SHARE', '0.9'))].min
        max_position = [0.33r, Rational(ENV.fetch('MAX_POSITION_SHARE', '0.33'))].min
        shares + amount <= (total - (amount - plan[:reserved_gross])) * max_shares && amount < (shares + plan[:reserved_gross]) * max_position
      end

      def main_allows?(state, info, amount)
        return false unless %w[daily_buys pending_orders pending_sells quarantine last_buy daily_buy_attempts].all? { |k| state[k].is_a?(Hash) }
        return false if state['pending_orders'].any? || state['pending_sells'].values.any? { |s| s['figi'] == info.figi }
        return false if Helpers.instrument_quarantined?(state, info.figi) || Helpers.acted_today?(state, 'last_buy', info.ticker)

        cap = [1800, Rational(ENV.fetch('MAX_DAILY_BUY_RUB', '1800'))].min
        return false unless cap.positive? && Helpers.daily_buy_within_limit?(state, amount, max_daily_rub: cap)

        Helpers.daily_buy_attempt_within_limit?(state, info.ticker)
      end
    end
  end
end
