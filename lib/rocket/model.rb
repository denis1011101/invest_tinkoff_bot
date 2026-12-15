# frozen_string_literal: true

require 'time'
require_relative 'clock'
require_relative 'money'

module TradingLogic
  module Rocket
    # Чистая математика модели:
    # 1) сигнал роста и кратности объёма строго по завершённым 1-м свечам без взгляда в будущее;
    # 2) проверка спреда, стакана, планки, ухода цены и расчёт размера заявки с комиссией;
    # 3) моделирование исполнения покупки и лимитной продажи (включая исполнение между запусками).
    module Model
      module_function

      def evaluate_signal(candles:, now:, config:)
        completed = completed_candles(candles, now)
        return signal_fail(:no_completed_candles) if completed.empty?

        last = completed.last
        age_sec = now.utc - (last.time + Clock::MINUTE)
        return signal_fail(:stale_candles, candle_age_sec: age_sec.round(1)) if age_sec > config.max_candle_age_sec || age_sec.negative?

        window_start = last.time - ((config.window_minutes - 1) * Clock::MINUTE)
        session_start = Clock.session_start_for_window(window_start, last.time + Clock::MINUTE)
        return signal_fail(:window_crosses_session) unless session_start

        ref = find_reference_candle(completed, window_start: window_start, session_start: session_start, max_gap_min: config.max_ref_gap_min)
        return signal_fail(:missing_reference_candle) unless ref

        build_signal_metrics(completed, last: last, ref: ref, window_start: window_start, session_start: session_start, config: config)
      end

      def validate_order_book(book:, now:, config:, signal_close: nil)
        return { ok: false, reason: 'order_book_unavailable' } unless book
        return { ok: false, reason: 'empty_order_book' } if book.bids.empty? || book.asks.empty?

        freshness = check_book_freshness(book, now, config.book_max_age_sec)
        return freshness unless freshness[:ok]

        best_bid = book.bids.first.price
        best_ask = book.asks.first.price
        return { ok: false, reason: 'invalid_order_book_prices' } unless best_bid&.positive? && best_ask&.positive? && best_bid < best_ask
        return { ok: false, reason: 'at_limit_up' } if book.limit_up&.positive? && best_ask >= book.limit_up

        mid = (best_bid + best_ask) / 2
        spread = (best_ask - best_bid) / mid
        return { ok: false, reason: 'spread_too_wide', spread: spread } if spread > config.max_spread

        chase = signal_close&.positive? ? ((best_ask - signal_close) / signal_close) : Rational(0)
        return { ok: false, reason: 'chase_too_high', chase: chase, spread: spread } if chase > config.max_chase

        pullback = signal_close&.positive? ? ((signal_close - best_ask) / signal_close) : Rational(0)
        return { ok: false, reason: 'pullback_too_deep', pullback: pullback, spread: spread } if pullback > config.max_pullback

        { ok: true, best_bid: best_bid, best_ask: best_ask, spread: spread, chase: chase, pullback: pullback }
      end

      # Планирует виртуальную лимитную покупку (целые лоты, комиссия входит в бюджет и потолок,
      # цель выхода проверяется на строго положительный чистый результат до расхода попытки).
      def plan_buy_order(book:, lot_size:, tick:, variant:, remaining_ceiling:, config:)
        return { ok: false, reason: 'invalid_instrument_params' } unless lot_size.to_i.positive? && tick&.positive?
        return { ok: false, reason: 'empty_order_book' } if book.nil? || book.asks.empty?

        limit_buy_price = Money.ceil_to_tick(book.asks.first.price, tick)
        budget_cap = [config.attempt_budget, remaining_ceiling].min
        max_lots = max_affordable_lots(limit_buy_price: limit_buy_price, lot_size: lot_size, budget: budget_cap, fee_rate: config.fee_rate)
        if max_lots < 1
          reason = remaining_ceiling < config.attempt_budget ? 'ceiling_exceeded' : 'lot_exceeds_budget'
          return { ok: false, reason: reason }
        end

        available_lots = ask_lots_up_to(book.asks, limit_buy_price)
        return { ok: false, reason: 'insufficient_book_liquidity' } if available_lots < 1

        lots = [max_lots, available_lots].min
        shares = lots * lot_size
        gross = limit_buy_price * shares
        buy_fee = Money.fee(gross, config.fee_rate)
        reserved_cost = gross + buy_fee

        sell_plan = compute_sell_limit(
          fill_price: limit_buy_price, lots: lots, lot_size: lot_size,
          buy_total_cost: reserved_cost, target: variant.target, tick: tick, fee_rate: config.fee_rate
        )
        unless sell_plan[:nominal_net_pnl].positive?
          return { ok: false, reason: 'non_positive_net_target', nominal_net_pnl: sell_plan[:nominal_net_pnl] }
        end

        {
          ok: true, lots: lots, lot_size: lot_size, shares: shares,
          limit_buy_price: limit_buy_price, reserved_gross: gross, reserved_fee: buy_fee,
          reserved_cost: reserved_cost, expected_sell_price: sell_plan[:sell_price],
          expected_net_pnl: sell_plan[:expected_net_pnl]
        }
      end

      # Проверяет исполнение виртуальной лимитной покупки по повторному снимку стакана после задержки.
      def simulate_buy_fill(book:, limit_buy_price:, requested_lots:, lot_size:, now:, config:, submitted_at: nil)
        return { status: 'unfilled', reason: 'confirm_book_unavailable' } unless book
        return { status: 'unfilled', reason: 'confirm_book_empty' } if book.asks.empty?

        freshness = check_book_freshness(book, now, config.book_max_age_sec)
        unless freshness[:ok]
          reason = freshness[:reason] == 'missing_order_book_ts' ? 'confirm_book_missing_ts' : 'confirm_book_stale'
          return { status: 'unfilled', reason: reason }
        end

        return { status: 'unfilled', reason: 'confirm_book_older_than_submission' } if submitted_at && book.orderbook_ts.utc < submitted_at.utc

        filled_lots, gross = sweep_asks(book.asks, limit_buy_price: limit_buy_price, requested_lots: requested_lots, lot_size: lot_size)
        return { status: 'unfilled', reason: 'price_moved_away', best_ask: book.asks.first.price } if filled_lots < 1

        shares = filled_lots * lot_size
        fill_price = gross / shares
        buy_fee = Money.fee(gross, config.fee_rate)
        filled_at = [now.utc, book.orderbook_ts.utc].max
        {
          status: filled_lots == requested_lots ? 'filled' : 'partial_fill',
          filled_lots: filled_lots,
          requested_lots: requested_lots,
          shares: shares,
          fill_price: fill_price,
          buy_gross: gross,
          buy_fee: buy_fee,
          buy_total_cost: gross + buy_fee,
          filled_at: filled_at
        }
      end

      # Строит цену лимитной продажи от цены исполнения. Гарантирует строго положительный
      # чистый результат после обеих комиссий, шага цены и округления комиссий вверх до копеек.
      def compute_sell_limit(fill_price:, lots:, lot_size:, buy_total_cost:, target:, tick:, fee_rate:)
        shares = lots * lot_size
        nominal_price = Money.ceil_to_tick(fill_price * (Rational(1) + target), tick)
        nominal_net = net_pnl_for_sell(nominal_price, shares: shares, buy_total_cost: buy_total_cost, fee_rate: fee_rate)

        sell_price = nominal_price
        adjusted = false
        while net_pnl_for_sell(sell_price, shares: shares, buy_total_cost: buy_total_cost, fee_rate: fee_rate) <= 0
          sell_price += tick
          adjusted = true
        end

        sell_gross = sell_price * shares
        sell_fee = Money.fee(sell_gross, fee_rate)
        {
          nominal_price: nominal_price,
          nominal_net_pnl: nominal_net,
          sell_price: sell_price,
          sell_gross: sell_gross,
          sell_fee: sell_fee,
          expected_net_pnl: sell_gross - sell_fee - buy_total_cost,
          adjusted_for_positive_net: adjusted
        }
      end

      # Проверяет исполнение лимитной продажи: сначала по завершённым 1-м свечам строго ПОСЛЕ
      # минуты входа (между запусками), затем по живому стакану (лучший bid >= лимита).
      # При сбое чтения свечей (candles_ok: false) не продвигает checked_until дальше safe_checked_until.
      def check_exit(position:, candles:, live_book:, now:, config:, candles_ok: true, safe_checked_until: nil)
        opened_at = Time.parse(position['opened_at'].to_s).utc
        sell_limit = Money.to_r(position['sell_limit_price'])
        buy_cost = Money.to_r(position['buy_total_cost'])
        shares = position['shares'].to_i
        lots = position['lots'].to_i

        earliest_candle = Clock.floor_minute(opened_at) + Clock::MINUTE
        eligible = completed_candles(candles, now).select { |c| c.time >= earliest_candle }

        trigger = eligible.find { |c| candle_triggers_sell?(c, sell_limit, config.exit_fill_mode) }
        if trigger
          return build_exit_fill(
            sell_limit: sell_limit, shares: shares, buy_cost: buy_cost, fee_rate: config.fee_rate,
            exited_at: trigger.time + Clock::MINUTE,
            fill_source: "between_runs_candle_high_#{config.exit_fill_mode}",
            assumptions: ['limit_fill_at_order_price', "between_runs_1m_high_#{config.exit_fill_mode}"]
          )
        end

        live_fill = check_live_book_exit(
          live_book: live_book, opened_at: opened_at, now: now, sell_limit: sell_limit,
          lots: lots, shares: shares, buy_cost: buy_cost, config: config
        )
        return live_fill if live_fill

        checked_until = compute_checked_until(
          candles_ok: candles_ok, safe_checked_until: safe_checked_until, eligible: eligible, now: now
        )
        { filled: false, checked_until: checked_until }
      end

      def completed_candles(candles, now)
        Array(candles)
          .select { |c| c.complete && (c.time + Clock::MINUTE) <= now.utc }
          .sort_by(&:time)
      end

      def find_reference_candle(completed, window_start:, session_start:, max_gap_min:)
        earliest_ref = [session_start, window_start - (max_gap_min * Clock::MINUTE)].max
        completed.rfind { |c| c.time < window_start && c.time >= earliest_ref && c.close&.positive? }
      end

      def build_signal_metrics(completed, last:, ref:, window_start:, session_start:, config:)
        return signal_fail(:invalid_prices) unless last.close&.positive? && ref.close&.positive?

        baseline_start = [session_start, window_start - (config.baseline_minutes * Clock::MINUTE)].max
        baseline_slots = ((window_start - baseline_start) / Clock::MINUTE).to_i
        return signal_fail(:insufficient_baseline_slots, baseline_slots: baseline_slots) if baseline_slots < config.baseline_min_slots

        baseline_candles = completed.select { |c| c.time >= baseline_start && c.time < window_start }
        active_minutes = baseline_candles.count { |c| c.volume.positive? }
        return signal_fail(:insufficient_active_minutes, active_minutes: active_minutes) if active_minutes < config.baseline_min_active

        baseline_volume = baseline_candles.sum(&:volume)
        expected_volume = Rational(baseline_volume * config.window_minutes, baseline_slots)
        return signal_fail(:zero_baseline_volume) unless expected_volume.positive?

        window_candles = completed.select { |c| c.time.between?(window_start, last.time) }
        window_volume = window_candles.sum(&:volume)
        return signal_fail(:zero_window_volume) unless window_volume.positive?

        {
          ok: true,
          growth: (last.close - ref.close) / ref.close,
          volume_multiple: Rational(window_volume) / expected_volume,
          signal_close: last.close,
          ref_close: ref.close,
          window_volume: window_volume,
          expected_window_volume: expected_volume,
          baseline_slots: baseline_slots,
          active_minutes: active_minutes,
          candle_time: last.time,
          ref_candle_time: ref.time
        }
      end

      def signal_fail(reason, **extra)
        { ok: false, reason: reason.to_s }.merge(extra)
      end

      def check_book_freshness(book, now, max_age_sec)
        ts = book.orderbook_ts
        return { ok: false, reason: 'missing_order_book_ts' } if ts.nil?

        age = now.utc - ts.utc
        return { ok: false, reason: 'stale_order_book', book_age_sec: age.round(1) } if age > max_age_sec || age < -30

        { ok: true }
      end

      def compute_checked_until(candles_ok:, safe_checked_until:, eligible:, now:)
        completed_boundary = Clock.floor_minute(now)
        unless candles_ok
          return safe_checked_until ? [safe_checked_until.utc, completed_boundary].min : nil
        end

        return completed_boundary if eligible.empty?

        [eligible.last.time + Clock::MINUTE, completed_boundary].min
      end

      def max_affordable_lots(limit_buy_price:, lot_size:, budget:, fee_rate:)
        lot_gross = limit_buy_price * lot_size
        return 0 unless lot_gross.positive? && budget.positive?

        est = (budget / (lot_gross * (Rational(1) + fee_rate))).floor
        lots = [est + 1, 0].max
        lots -= 1 while lots.positive? && ((lot_gross * lots) + Money.fee(lot_gross * lots, fee_rate)) > budget
        lots
      end

      def ask_lots_up_to(asks, limit_price)
        asks.sum { |lvl| lvl.price <= limit_price ? lvl.quantity : 0 }
      end

      def sweep_asks(asks, limit_buy_price:, requested_lots:, lot_size:)
        remaining = requested_lots
        filled = 0
        gross = Rational(0)

        asks.each do |lvl|
          break if remaining <= 0 || lvl.price > limit_buy_price
          next unless lvl.quantity.positive?

          take = [remaining, lvl.quantity].min
          filled += take
          remaining -= take
          gross += lvl.price * take * lot_size
        end
        [filled, gross]
      end

      def net_pnl_for_sell(sell_price, shares:, buy_total_cost:, fee_rate:)
        gross = sell_price * shares
        gross - Money.fee(gross, fee_rate) - buy_total_cost
      end

      def candle_triggers_sell?(candle, sell_limit, mode)
        return false unless candle.high&.positive?

        mode == :touch ? candle.high >= sell_limit : candle.high > sell_limit
      end

      def check_live_book_exit(live_book:, opened_at:, now:, sell_limit:, lots:, shares:, buy_cost:, config:)
        return nil unless live_book && now.utc > opened_at && !live_book.bids.empty?
        return nil unless check_book_freshness(live_book, now, config.book_max_age_sec)[:ok]
        return nil unless live_book.orderbook_ts.utc > opened_at.utc

        bid_lots = live_book.bids.sum { |lvl| lvl.price >= sell_limit ? lvl.quantity : 0 }
        return nil if bid_lots < lots

        build_exit_fill(
          sell_limit: sell_limit, shares: shares, buy_cost: buy_cost, fee_rate: config.fee_rate,
          exited_at: now.utc,
          fill_source: 'live_order_book_bid',
          assumptions: %w[limit_fill_at_order_price live_bid_liquidity_checked]
        )
      end

      def build_exit_fill(sell_limit:, shares:, buy_cost:, fee_rate:, exited_at:, fill_source:, assumptions:)
        sell_gross = sell_limit * shares
        sell_fee = Money.fee(sell_gross, fee_rate)
        net = sell_gross - sell_fee - buy_cost
        return { filled: false, reason: 'non_positive_exit_blocked' } unless net.positive?

        {
          filled: true,
          exit_price: sell_limit,
          sell_gross: sell_gross,
          sell_fee: sell_fee,
          realized_net_pnl: net,
          exited_at: exited_at,
          fill_source: fill_source,
          assumptions: assumptions
        }
      end

      private_class_method :completed_candles, :find_reference_candle, :build_signal_metrics, :signal_fail,
                           :check_book_freshness, :compute_checked_until, :max_affordable_lots, :ask_lots_up_to,
                           :sweep_asks, :net_pnl_for_sell, :candle_triggers_sell?, :check_live_book_exit,
                           :build_exit_fill
    end
  end
end
