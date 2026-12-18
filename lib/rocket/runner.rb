# frozen_string_literal: true

require 'time'
require_relative '../market_cache'
require_relative '../moex_iss'
require_relative 'clock'
require_relative 'config'
require_relative 'ledger'
require_relative 'market_data'
require_relative 'model'
require_relative 'money'
require_relative 'signal_log'
require_relative 'state_store'
require_relative 'universe'

module TradingLogic
  module Rocket
    # Одноразовый прогон симуляции «Ракета» (вызывается раз в минуту через cron).
    # Гарантии:
    # - работает только с рыночными данными (реальные поручения брокеру исключены);
    # - отдельный lock, атомарная запись состояния, защита от повторного запуска в ту же минуту;
    # - при повреждённом состоянии fail-closed без обнуления лимитов;
    # - три варианта изолированы друг от друга.
    class Runner
      DEFAULT_SCHEDULE_CACHE = File.expand_path('../../tmp/trading_schedules_cache.json', __dir__)
      LIVE_BOOK_EXIT_PROXIMITY = Rational(998, 1000)

      def initialize(market_data:, state_store: nil, signal_log: nil,
                     config: Config.from_env, notifier: nil, signals_only: false,
                     market_cache_path: MarketCache::CACHE_PATH,
                     moex_index_cache_path: MoexISS::CACHE_PATH,
                     trading_schedule_cache_path: DEFAULT_SCHEDULE_CACHE,
                     clock: -> { Time.now.utc },
                     sleeper: Kernel.method(:sleep),
                     logger: nil)
        @market_data = market_data
        @state_store = state_store || StateStore.new(state_path: signals_only ? StateStore::SCANNER_PATH : StateStore::DEFAULT_STATE_PATH)
        @signal_log = signal_log || SignalLog.new(path: signals_only ? SignalLog::LIVE_PATH : SignalLog::DEFAULT_PATH)
        @config = config
        @signals_only = signals_only
        @notifier = notifier
        @market_cache_path = market_cache_path
        @moex_index_cache_path = moex_index_cache_path
        @trading_schedule_cache_path = trading_schedule_cache_path
        @clock = clock
        @sleeper = sleeper
        @logger = logger
      end

      def run
        @state_store.with_lock { execute_locked }
      rescue StateStore::LockBusyError => e
        @logger&.info("Rocket: skipped — #{e.message}")
        { status: :locked, skipped: true, events: [] }
      end

      private

      def execute_locked
        now = @clock.call.utc
        minute_key = Clock.minute_key(now)
        day_key = Clock.day_key(now)
        state = @state_store.load

        if Clock.weekend?(now)
          @logger&.info("Rocket: weekend #{day_key} (MSK) skipped")
          return { status: :weekend, day_key: day_key, skipped: true, now: now, events: [], state: state, quotes: {} }
        end

        if state['last_run_minute'] == minute_key
          @logger&.info("Rocket: duplicate minute #{minute_key} skipped")
          return { status: :duplicate_minute, minute: minute_key, skipped: true, events: [], state: state, quotes: {} }
        end

        events = @signals_only ? [] : recover_reservations!(state, now: now)
        universe = load_universe(now)
        quotes = fetch_batch_quotes(state, universe)

        # В симуляции сопровождение открытых позиций идёт в рабочие дни даже при исчерпанной
        # дневной попытке, после смены дня или при устаревшем кэше универсума.
        events.concat(accompany_open_positions!(state, quotes: quotes, now: now)) unless @signals_only

        if universe[:ok]
          scan_candidates!(state, universe: universe[:instruments], quotes: quotes, now: now, day_key: day_key, events: events)
        else
          @logger&.warn("Rocket: entry scan skipped — universe unavailable (#{universe[:reason]})")
        end

        state['mode'] = 'signals_only' if @signals_only
        state['last_run_minute'] = minute_key
        state['last_run_at'] = now.utc.iso8601
        @state_store.save(state)

        result = {
          status: :ok, skipped: false, now: now, day_key: day_key,
          universe: universe, quotes: quotes, events: events, state: state
        }
        notify_if_needed(result) unless @signals_only
        result
      end

      def recover_reservations!(state, now:)
        events = []
        @config.variants.each do |variant|
          recovered = Ledger.recover_interrupted_reservations!(state['variants'][variant.key], now: now)
          recovered.each do |ord|
            events << { type: :attempt_recovered_unfilled, variant: variant.key,
                        ticker: ord['ticker'], figi: ord['figi'], reason: 'interrupted_previous_run' }
          end
        end
        events
      end

      def load_universe(now)
        Universe.load(
          market_cache_path: @market_cache_path,
          moex_index_cache_path: @moex_index_cache_path,
          max_age_hours: @config.cache_max_age_hours,
          now: now
        )
      end

      def fetch_batch_quotes(state, universe)
        open_figis = @config.variants.flat_map { |v| state['variants'][v.key]['open_positions'].map { |p| p['figi'] } }
        uni_figis = universe[:ok] ? universe[:instruments].map { |item| item[:figi] } : []
        all_figis = (open_figis + uni_figis).uniq
        return {} if all_figis.empty?

        @market_data.last_prices(all_figis)
      end

      def accompany_open_positions!(state, quotes:, now:)
        events = []
        grouped = group_open_positions_by_figi(state)
        grouped.each do |figi, entries|
          candle_res, live_book = load_exit_data(figi, entries, quote: quotes[figi], now: now)
          entries.each do |entry|
            pos = entry[:position]
            res = Model.check_exit(
              position: pos, candles: candle_res[:candles], live_book: live_book, now: now, config: @config,
              candles_ok: candle_res[:ok], safe_checked_until: candle_res[:safe_checked_until]
            )
            if res[:filled]
              closed = Ledger.close_position!(entry[:variant_state], position_id: pos['position_id'], exit_result: res)
              events << {
                type: :exit_filled, variant: entry[:variant].key, ticker: closed['ticker'], figi: figi,
                lots: closed['lots'], exit_price: res[:exit_price], realized_net_pnl: res[:realized_net_pnl],
                fill_source: res[:fill_source], assumptions: res[:assumptions]
              }
            elsif res[:checked_until]
              advance_exit_checked_at!(pos, res[:checked_until])
            end
          end
        end
        events
      end

      def group_open_positions_by_figi(state)
        grouped = Hash.new { |h, k| h[k] = [] }
        @config.variants.each do |variant|
          v_state = state['variants'][variant.key]
          v_state['open_positions'].each do |pos|
            grouped[pos['figi']] << { variant: variant, variant_state: v_state, position: pos }
          end
        end
        grouped
      end

      def load_exit_data(figi, entries, quote:, now:)
        earliest = entries.map { |e| Time.parse((e[:position]['last_exit_checked_at'] || e[:position]['opened_at']).to_s).utc }.min
        candle_res = fetch_exit_candles(figi, from: earliest - Clock::MINUTE, to: now)

        min_limit = entries.filter_map { |e| Money.to_r(e[:position]['sell_limit_price']) }.min
        live_price = quote&.fetch(:price, nil)
        live_book = if min_limit && live_price && live_price >= (min_limit * LIVE_BOOK_EXIT_PROXIMITY)
                      @market_data.order_book(figi: figi, depth: @config.book_depth)
                    end
        [candle_res, live_book]
      end

      def fetch_exit_candles(figi, from:, to:)
        return { ok: true, candles: [], safe_checked_until: to.utc } unless Clock.session_possible?(from, to)
        return @market_data.candles_1m_result(figi: figi, from: from, to: to) if @market_data.respond_to?(:candles_1m_result)

        candles = @market_data.candles_1m(figi: figi, from: from, to: to)
        { ok: !candles.nil?, candles: Array(candles), safe_checked_until: candles.nil? ? nil : to.utc }
      end

      def advance_exit_checked_at!(pos, checked_until)
        prev = Time.parse((pos['last_exit_checked_at'] || pos['opened_at']).to_s).utc
        pos['last_exit_checked_at'] = [prev, checked_until.utc].max.iso8601
      rescue ArgumentError
        pos['last_exit_checked_at'] = checked_until.utc.iso8601
      end

      def scan_candidates!(state, universe:, quotes:, now:, day_key:, events:)
        candidates = select_prefilter_candidates(state, universe: universe, quotes: quotes, now: now)
        record_price_snapshot!(state, quotes: quotes, now: now)
        return unless Clock.in_session?(now)

        candidates.each do |item|
          process_candidate!(state, item: item, now: now, day_key: day_key, events: events)
        end
      end

      def select_prefilter_candidates(state, universe:, quotes:, now:)
        affordable = universe.select { |item| affordable_by_budget?(item, quotes.dig(item[:figi], :price)) }
        ref_prices = reference_snapshot_prices(state['price_history'], now: now)
        return affordable.first(@config.max_candle_calls) if ref_prices.nil?

        min_growth = @config.variants.map(&:growth).min
        threshold = min_growth * @config.prefilter_factor
        movers = affordable.filter_map do |item|
          cur = quotes.dig(item[:figi], :price)
          ref = Money.to_r(ref_prices[item[:figi]])
          next unless cur&.positive? && ref&.positive?

          move = (cur - ref) / ref
          [move, item] if move >= threshold
        end
        movers.sort_by { |move, _| -move }.first(@config.max_candle_calls).map(&:last)
      end

      def affordable_by_budget?(item, live_price)
        return false unless live_price&.positive? && item[:lot].to_i.positive?

        lot_gross = live_price * item[:lot].to_i
        (lot_gross + Money.fee(lot_gross, @config.fee_rate)) <= @config.attempt_budget
      end

      def reference_snapshot_prices(history, now:)
        min_age = @config.window_minutes * Clock::MINUTE
        max_age = @config.max_ref_gap_min * Clock::MINUTE
        eligible = Array(history).filter_map do |snap|
          at = Time.parse(snap['at'].to_s).utc
          age = now.utc - at
          next unless age.between?(min_age, max_age) && Clock.session_start_for_window(at, now)

          [age, snap['prices']]
        rescue ArgumentError
          nil
        end
        eligible.min_by(&:first)&.last
      end

      def record_price_snapshot!(state, quotes:, now:)
        cutoff = now.utc - (@config.history_minutes * Clock::MINUTE)
        state['price_history'].select! do |snap|
          Time.parse(snap['at'].to_s).utc >= cutoff
        rescue ArgumentError
          false
        end

        prices = quotes.transform_values { |q| Money.dump(q[:price]) }
        state['price_history'] << { 'at' => now.utc.iso8601, 'prices' => prices } unless prices.empty?
      end

      def process_candidate!(state, item:, now:, day_key:, events:)
        lookback_sec = (@config.baseline_minutes + @config.window_minutes + @config.max_ref_gap_min + 5) * Clock::MINUTE
        candles = @market_data.candles_1m(figi: item[:figi], from: now - lookback_sec, to: now)
        metrics = Model.evaluate_signal(candles: candles, now: now, config: @config)
        return unless metrics[:ok]

        matching = @config.variants.select { |v| metrics[:growth] >= v.growth && metrics[:volume_multiple] >= v.volume }
        matching.select! { |v| v.key == 'sensitive' } if @signals_only
        return if matching.empty?

        info = @market_data.instrument_info(ticker: item[:ticker])
        book = @market_data.order_book(figi: item[:figi], depth: @config.book_depth)
        market_gate = evaluate_candidate_market_gate(info: info, book: book, metrics: metrics, now: now)

        if @signals_only
          variant = matching.first
          decision = { eligible: market_gate[:ok], skip_reason: market_gate[:reason] }
          return log_signal_if_due!(state['variants'].fetch(variant.key), variant: variant, item: item, metrics: metrics,
                                                                          market_gate: market_gate, decision: decision, now: now, events: events)
        end

        submissions = evaluate_matching_variants(
          state, matching: matching, item: item, info: info, book: book,
                 metrics: metrics, market_gate: market_gate, now: now, day_key: day_key, events: events
        )
        execute_submissions!(
          state, submissions: submissions, item: item, info: info,
                 day_key: day_key, signal_candle_time: metrics[:candle_time], events: events
        )
      end

      def evaluate_candidate_market_gate(info:, book:, metrics:, now:)
        return { ok: false, reason: 'instrument_not_tradable' } unless @market_data.tradable_instrument?(info)

        session = @market_data.session_open?(exchange: info.exchange, now: now, cache_path: @trading_schedule_cache_path)
        return { ok: false, reason: "session_#{session[:reason]}" } unless session[:open]

        book_check = Model.validate_order_book(book: book, signal_close: metrics[:signal_close], now: now, config: @config)
        return book_check unless book_check[:ok]

        { ok: true, book_check: book_check }
      end

      def evaluate_matching_variants(state, matching:, item:, info:, book:, metrics:, market_gate:, now:, day_key:, events:)
        submissions = []
        matching.each do |variant|
          v_state = state['variants'][variant.key]
          decision = decide_variant_entry(v_state, variant: variant, item: item, info: info, book: book,
                                                   market_gate: market_gate, day_key: day_key)
          log_signal_if_due!(v_state, variant: variant, item: item, metrics: metrics,
                                      market_gate: market_gate, decision: decision, now: now, events: events)
          submissions << { variant: variant, variant_state: v_state, plan: decision[:plan] } if decision[:eligible]
        end
        submissions
      end

      def decide_variant_entry(v_state, variant:, item:, info:, book:, market_gate:, day_key:)
        return { eligible: false, skip_reason: 'daily_attempt_used' } if Ledger.day_attempt_used?(v_state, day_key)
        if Ledger.holds_instrument?(v_state, ticker: item[:ticker], figi: item[:figi])
          return { eligible: false, skip_reason: 'already_open_instrument' }
        end
        return { eligible: false, skip_reason: market_gate[:reason] } unless market_gate[:ok]

        remaining = Ledger.remaining_ceiling(v_state, @config.cost_ceiling)
        plan = Model.plan_buy_order(
          book: book, lot_size: info.lot, tick: info.min_price_increment,
          variant: variant, remaining_ceiling: remaining, config: @config
        )
        return { eligible: false, skip_reason: plan[:reason] } unless plan[:ok]

        { eligible: true, plan: plan }
      end

      def log_signal_if_due!(v_state, variant:, item:, metrics:, market_gate:, decision:, now:, events:)
        return if Ledger.signal_on_cooldown?(v_state, figi: item[:figi], now: now, cooldown_min: @config.signal_cooldown_min)

        Ledger.record_signal!(v_state, figi: item[:figi], now: now)
        record = {
          mode: @signals_only ? 'market_signal' : 'virtual_simulation',
          recorded_at: now.utc.iso8601,
          variant: variant.key,
          ticker: item[:ticker],
          figi: item[:figi],
          candle_time: metrics[:candle_time].utc.iso8601,
          growth_pct: (metrics[:growth] * 100).round(4).to_f,
          volume_multiple: metrics[:volume_multiple].round(3).to_f,
          signal_close: Money.dump(metrics[:signal_close]),
          ref_close: Money.dump(metrics[:ref_close]),
          window_volume: metrics[:window_volume],
          expected_window_volume: Money.dump(metrics[:expected_window_volume]),
          spread_pct: market_gate.dig(:book_check, :spread) ? (market_gate[:book_check][:spread] * 100).round(4).to_f : nil,
          eligible_for_attempt: decision[:eligible],
          skip_reason: decision[:skip_reason]
        }
        @signal_log.append(record)
        events << { type: :signal_recorded, variant: variant.key, ticker: item[:ticker], eligible: decision[:eligible],
                    skip_reason: decision[:skip_reason] }
      end

      def execute_submissions!(state, submissions:, item:, info:, day_key:, signal_candle_time:, events:)
        return if submissions.empty?

        submit_time = @clock.call.utc
        reserved = submissions.map do |sub|
          attempt_id = Ledger.reserve_attempt!(
            sub[:variant_state],
            day_key: day_key, ticker: item[:ticker], figi: item[:figi], plan: sub[:plan],
            ceiling: @config.cost_ceiling, now: submit_time, signal_candle_time: signal_candle_time
          )
          sub.merge(attempt_id: attempt_id, submitted_at: submit_time)
        end

        # Фиксируем расход дневной попытки и резерв на диске ДО ожидания исполнения.
        @state_store.save(state)

        @sleeper.call(@config.fill_delay_sec) if @config.fill_delay_sec.positive?
        confirm_book = @market_data.order_book(figi: item[:figi], depth: @config.book_depth)
        confirm_now = @clock.call.utc

        reserved.each do |sub|
          resolve_submission!(sub, confirm_book: confirm_book, info: info, day_key: day_key, now: confirm_now, events: events)
        end
      end

      def resolve_submission!(sub, confirm_book:, info:, day_key:, now:, events:)
        plan = sub[:plan]
        fill = Model.simulate_buy_fill(
          book: confirm_book, limit_buy_price: plan[:limit_buy_price],
          requested_lots: plan[:lots], lot_size: info.lot, now: now, config: @config,
          submitted_at: sub[:submitted_at]
        )
        if fill[:status] == 'unfilled'
          Ledger.finalize_attempt_unfilled!(
            sub[:variant_state], day_key: day_key, attempt_id: sub[:attempt_id],
                                 reason: fill[:reason], now: now
          )
          events << {
            type: :buy_unfilled, variant: sub[:variant].key, ticker: info.ticker, figi: info.figi,
            reason: fill[:reason], limit_buy_price: plan[:limit_buy_price]
          }
          return
        end

        sell_plan = Model.compute_sell_limit(
          fill_price: fill[:fill_price], lots: fill[:filled_lots], lot_size: info.lot,
          buy_total_cost: fill[:buy_total_cost], target: sub[:variant].target,
          tick: info.min_price_increment, fee_rate: @config.fee_rate
        )
        pos = Ledger.finalize_attempt_filled!(
          sub[:variant_state], day_key: day_key, attempt_id: sub[:attempt_id],
                               fill: fill, sell_plan: sell_plan, instrument: info, now: now
        )
        events << {
          type: :buy_filled, variant: sub[:variant].key, ticker: info.ticker, figi: info.figi,
          status: fill[:status], lots: fill[:filled_lots], fill_price: fill[:fill_price],
          buy_total_cost: fill[:buy_total_cost], sell_limit_price: sell_plan[:sell_price],
          expected_net_pnl: sell_plan[:expected_net_pnl], position_id: pos['position_id']
        }
      end

      def notify_if_needed(result)
        return unless @notifier && @config.telegram_ready?

        notable = result[:events].any? { |e| %i[buy_filled buy_unfilled exit_filled].include?(e[:type]) }
        return unless notable

        @notifier.notify(result)
      rescue StandardError => e
        @logger&.warn("Rocket: Telegram notification failed: #{e.class}: #{e.message}")
      end
    end
  end
end
