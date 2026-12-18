# frozen_string_literal: true

require 'securerandom'
require 'time'
require_relative 'clock'
require_relative 'money'

module TradingLogic
  module Rocket
    # Учёт и инварианты одного независимого варианта симуляции:
    # дневная попытка (рабочие дни пн–пт по Москве), потолок себестоимости с учётом резервов,
    # запрет усреднения, открытые и закрытые виртуальные позиции.
    module Ledger
      module_function

      def day_attempt_used?(v_state, day_key)
        v_state['attempts_by_day'].key?(day_key)
      end

      def open_cost(v_state)
        v_state['open_positions'].sum(Rational(0)) { |pos| Money.to_r(pos['buy_total_cost']) || Rational(0) }
      end

      def reserved_cost(v_state)
        v_state['reserved_orders'].sum(Rational(0)) { |ord| Money.to_r(ord['reserved_cost']) || Rational(0) }
      end

      def committed_cost(v_state)
        open_cost(v_state) + reserved_cost(v_state)
      end

      def remaining_ceiling(v_state, ceiling)
        rem = ceiling - committed_cost(v_state)
        rem.positive? ? rem : Rational(0)
      end

      # Запрет усреднения: нельзя открывать вторую позицию по уже открытому или зарезервированному тикеру/FIGI.
      def holds_instrument?(v_state, ticker:, figi:)
        norm_ticker = ticker.to_s.upcase
        norm_figi = figi.to_s
        (v_state['open_positions'] + v_state['reserved_orders']).any? do |item|
          item['figi'].to_s == norm_figi || item['ticker'].to_s.upcase == norm_ticker
        end
      end

      def signal_on_cooldown?(v_state, figi:, now:, cooldown_min:)
        return false if cooldown_min <= 0

        raw_ts = v_state['signal_cooldowns'][figi]
        return false if raw_ts.nil?

        (now.utc - Time.parse(raw_ts.to_s).utc) < (cooldown_min * Clock::MINUTE)
      rescue ArgumentError
        false
      end

      def record_signal!(v_state, figi:, now:)
        v_state['signal_cooldowns'][figi] = now.utc.iso8601
        v_state['stats']['signals_count'] = v_state['stats'].fetch('signals_count', 0).to_i + 1
      end

      # Резервирует и СРАЗУ расходует дневную попытку до проверки исполнения.
      def reserve_attempt!(v_state, day_key:, ticker:, figi:, plan:, ceiling:, now:, signal_candle_time:)
        raise ArgumentError, "daily attempt already used for #{day_key}" if day_attempt_used?(v_state, day_key)
        raise ArgumentError, "averaging forbidden for #{ticker}" if holds_instrument?(v_state, ticker: ticker, figi: figi)
        raise ArgumentError, 'cost ceiling exceeded' if committed_cost(v_state) + plan[:reserved_cost] > ceiling

        attempt_id = SecureRandom.uuid
        entry = {
          'attempt_id' => attempt_id,
          'day_key' => day_key,
          'ticker' => ticker,
          'figi' => figi,
          'requested_lots' => plan[:lots],
          'lot_size' => plan[:lot_size],
          'limit_buy_price' => Money.dump(plan[:limit_buy_price]),
          'reserved_cost' => Money.dump(plan[:reserved_cost]),
          'submitted_at' => now.utc.iso8601,
          'signal_candle_time' => signal_candle_time.utc.iso8601,
          'status' => 'submitted'
        }
        v_state['attempts_by_day'][day_key] = entry.dup
        v_state['reserved_orders'] << entry
        v_state['stats']['attempts_count'] = v_state['stats'].fetch('attempts_count', 0).to_i + 1
        attempt_id
      end

      def finalize_attempt_filled!(v_state, day_key:, attempt_id:, fill:, sell_plan:, instrument:, now:)
        effective_now = fill[:filled_at] || now
        remove_reserved!(v_state, attempt_id)
        attempt = update_day_attempt!(
          v_state, day_key,
          'status' => fill[:status],
          'resolved_at' => Clock.iso8601(effective_now),
          'filled_lots' => fill[:filled_lots],
          'fill_price' => Money.dump(fill[:fill_price]),
          'buy_gross' => Money.dump(fill[:buy_gross]),
          'buy_fee' => Money.dump(fill[:buy_fee]),
          'buy_total_cost' => Money.dump(fill[:buy_total_cost]),
          'sell_limit_price' => Money.dump(sell_plan[:sell_price]),
          'expected_net_pnl' => Money.dump(sell_plan[:expected_net_pnl])
        )
        v_state['attempts'] << attempt.dup
        v_state['stats']['filled_count'] = v_state['stats'].fetch('filled_count', 0).to_i + 1

        position = build_open_position(
          attempt_id: attempt_id, day_key: day_key, fill: fill, sell_plan: sell_plan,
          instrument: instrument, now: effective_now
        )
        v_state['open_positions'] << position
        position
      end

      def finalize_attempt_unfilled!(v_state, day_key:, attempt_id:, reason:, now:, details: {})
        remove_reserved!(v_state, attempt_id)
        attempt = update_day_attempt!(
          v_state, day_key,
          { 'status' => 'unfilled', 'reason' => reason.to_s, 'resolved_at' => now.utc.iso8601 }.merge(details)
        )
        v_state['attempts'] << attempt.dup
        v_state['stats']['unfilled_count'] = v_state['stats'].fetch('unfilled_count', 0).to_i + 1
        attempt
      end

      # Зачищает подвисшие резервы после аварийного обрыва предыдущего процесса:
      # дневная попытка остаётся израсходованной, а резерв себестоимости освобождается.
      def recover_interrupted_reservations!(v_state, now:)
        return [] if v_state['reserved_orders'].empty?

        recovered = v_state['reserved_orders'].dup
        recovered.each do |ord|
          day_key = ord['day_key'] || day_key_from_entry(ord, fallback: now)
          finalize_attempt_unfilled!(
            v_state,
            day_key: day_key,
            attempt_id: ord['attempt_id'],
            reason: 'interrupted_previous_run',
            now: now
          )
        end
        recovered
      end

      def close_position!(v_state, position_id:, exit_result:)
        net_pnl = exit_result[:realized_net_pnl]
        raise ArgumentError, "refusing non-positive exit pnl=#{net_pnl.inspect}" unless net_pnl&.positive?

        index = v_state['open_positions'].index { |pos| pos['position_id'] == position_id }
        raise ArgumentError, "open position not found: #{position_id}" unless index

        pos = v_state['open_positions'].delete_at(index)
        closed = pos.merge(
          'status' => 'closed',
          'exit_price' => Money.dump(exit_result[:exit_price]),
          'sell_gross' => Money.dump(exit_result[:sell_gross]),
          'sell_fee' => Money.dump(exit_result[:sell_fee]),
          'realized_net_pnl' => Money.dump(net_pnl),
          'exited_at' => exit_result[:exited_at].utc.iso8601,
          'fill_source' => exit_result[:fill_source].to_s,
          'assumptions' => Array(exit_result[:assumptions])
        )
        v_state['closed_positions'] << closed
        v_state['stats']['closed_count'] = v_state['stats'].fetch('closed_count', 0).to_i + 1
        closed
      end

      def realized_net_pnl(v_state)
        v_state['closed_positions'].sum(Rational(0)) { |pos| Money.to_r(pos['realized_net_pnl']) || Rational(0) }
      end

      def unrealized_summary(v_state, quotes_by_figi:, fee_rate:)
        total_unrealized = Rational(0)
        missing_quotes = 0
        positions = v_state['open_positions'].map do |pos|
          item = position_unrealized(pos, quote: quotes_by_figi[pos['figi']], fee_rate: fee_rate)
          if item[:unrealized_net_pnl].nil?
            missing_quotes += 1
          else
            total_unrealized += item[:unrealized_net_pnl]
          end
          item
        end

        {
          stuck_cost: open_cost(v_state),
          reserved_cost: reserved_cost(v_state),
          committed_cost: committed_cost(v_state),
          realized_net_pnl: realized_net_pnl(v_state),
          unrealized_net_pnl: missing_quotes == positions.size && !positions.empty? ? nil : total_unrealized,
          incomplete_quotes: missing_quotes.positive?,
          positions: positions
        }
      end

      def position_unrealized(pos, quote:, fee_rate:)
        mark_price = quote.is_a?(Hash) ? quote[:price] : quote
        mark_r = Money.to_r(mark_price)
        shares = pos['shares'].to_i
        buy_cost = Money.to_r(pos['buy_total_cost'])

        unrealized = if mark_r&.positive? && shares.positive? && buy_cost
                       gross = mark_r * shares
                       gross - Money.fee(gross, fee_rate) - buy_cost
                     end

        {
          position_id: pos['position_id'],
          ticker: pos['ticker'],
          figi: pos['figi'],
          lots: pos['lots'].to_i,
          shares: shares,
          fill_price: Money.to_r(pos['fill_price']),
          sell_limit_price: Money.to_r(pos['sell_limit_price']),
          buy_total_cost: buy_cost,
          mark_price: mark_r,
          unrealized_net_pnl: unrealized,
          opened_at: pos['opened_at']
        }
      end

      def latest_quotes_from_history(state)
        prices = Array(state['price_history']).last&.fetch('prices', nil)
        return {} unless prices.is_a?(Hash)

        prices.each_with_object({}) do |(figi, raw_price), map|
          r = Money.to_r(raw_price)
          map[figi] = { price: r } if r&.positive?
        end
      end

      def build_open_position(attempt_id:, day_key:, fill:, sell_plan:, instrument:, now:)
        {
          'position_id' => SecureRandom.uuid,
          'attempt_id' => attempt_id,
          'day_key' => day_key,
          'ticker' => instrument.ticker,
          'figi' => instrument.figi,
          'lots' => fill[:filled_lots],
          'lot_size' => instrument.lot,
          'shares' => fill[:shares],
          'min_price_increment' => Money.dump(instrument.min_price_increment),
          'fill_price' => Money.dump(fill[:fill_price]),
          'buy_gross' => Money.dump(fill[:buy_gross]),
          'buy_fee' => Money.dump(fill[:buy_fee]),
          'buy_total_cost' => Money.dump(fill[:buy_total_cost]),
          'sell_limit_price' => Money.dump(sell_plan[:sell_price]),
          'nominal_target_price' => Money.dump(sell_plan[:nominal_price]),
          'expected_sell_fee' => Money.dump(sell_plan[:sell_fee]),
          'expected_net_pnl' => Money.dump(sell_plan[:expected_net_pnl]),
          'adjusted_for_positive_net' => sell_plan[:adjusted_for_positive_net],
          'opened_at' => Clock.iso8601(now),
          'last_exit_checked_at' => Clock.iso8601(now),
          'status' => 'open'
        }
      end

      def remove_reserved!(v_state, attempt_id)
        v_state['reserved_orders'].reject! { |ord| ord['attempt_id'] == attempt_id }
      end

      def update_day_attempt!(v_state, day_key, fields)
        entry = (v_state['attempts_by_day'][day_key] ||= { 'day_key' => day_key })
        entry.merge!(fields)
        entry
      end

      def day_key_from_entry(entry, fallback:)
        Time.parse(entry['submitted_at'].to_s).then { |t| Clock.day_key(t) }
      rescue ArgumentError
        Clock.day_key(fallback)
      end

      private_class_method :build_open_position, :remove_reserved!, :update_day_attempt!,
                           :day_key_from_entry, :position_unrealized
    end
  end
end
