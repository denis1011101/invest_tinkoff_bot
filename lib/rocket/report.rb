# frozen_string_literal: true

require_relative 'clock'
require_relative 'ledger'
require_relative 'money'

module TradingLogic
  module Rocket
    # Форматирует отчёт виртуальной симуляции.
    # Все сделки и итоги явно помечены как виртуальные; варианты показаны независимо и не складываются.
    module Report
      HEADER = '[ВИРТУАЛЬНО / СИМУЛЯЦИЯ «РАКЕТА» — РЕАЛЬНЫЕ ЗАЯВКИ НЕ ОТПРАВЛЯЮТСЯ]'

      module_function

      def build(state:, config:, now:, quotes: {}, events: [])
        day_key = Clock.day_key(now)
        effective_quotes = quotes.empty? ? Ledger.latest_quotes_from_history(state) : quotes
        variants = config.variants.map do |variant|
          v_state = state['variants'][variant.key]
          summary = Ledger.unrealized_summary(v_state, quotes_by_figi: effective_quotes, fee_rate: config.fee_rate)
          {
            key: variant.key,
            label: variant.label,
            growth_pct: variant.growth_pct,
            volume_multiple: variant.volume_multiple,
            target_pct: variant.target_pct,
            day_attempt: v_state['attempts_by_day'][day_key],
            stats: v_state['stats'],
            summary: summary
          }
        end
        {
          mode: 'virtual_simulation',
          now: now.utc,
          day_key: day_key,
          fee_rate_pct: (config.fee_rate * 100).round(3).to_f,
          variants: variants,
          events: Array(events)
        }
      end

      def compact_summary(result, config:)
        ts = Clock.msk(result[:now]).strftime('%Y-%m-%d %H:%M:%S %:z')
        uni = result[:universe]
        uni_str = uni&.fetch(:ok, false) ? "ok(#{uni[:instruments].size})" : "skip(#{uni&.fetch(:reason, 'n/a')})"
        open_counts = config.variants.map { |v| "#{v.key}:#{result[:state]['variants'][v.key]['open_positions'].size}" }.join('/')
        "[ВИРТУАЛЬНО] Ракета: #{ts} | день=#{result[:day_key]} | универсум=#{uni_str} | " \
          "открыто=#{open_counts} | события=#{Array(result[:events]).size}"
      end

      def format(report)
        lines = [
          HEADER,
          "Время (МСК): #{Clock.msk(report[:now]).strftime('%Y-%m-%d %H:%M:%S %:z')} | День: #{report[:day_key]} | " \
          "Комиссия: #{report[:fee_rate_pct]}%/стор.",
          'Варианты независимы (альтернативные симуляции, итоги не складываются):'
        ]

        report[:variants].each { |v| lines.concat(format_variant(v)) }

        notable = report[:events].reject { |e| e[:type] == :signal_recorded }
        unless notable.empty?
          lines << 'События запуска (виртуальные):'
          notable.each { |ev| lines << "  * #{format_event(ev)}" }
        end
        lines.join("\n")
      end

      def format_variant(v)
        s = v[:summary]
        stats = v[:stats]
        attempt = v[:day_attempt]
        attempt_str = attempt ? "использована (#{attempt['ticker']} #{attempt['status']})" : 'доступна'
        unrealized_str = Money.rub(s[:unrealized_net_pnl], signed: true)
        unrealized_str = "#{unrealized_str} (неполные котировки)" if s[:incomplete_quotes] && s[:unrealized_net_pnl]

        lines = [
          "- [#{v[:key]}] #{v[:label]} (рост>=#{v[:growth_pct]}%, объём>=x#{v[:volume_multiple]}, цель=+#{v[:target_pct]}%): " \
          "попытка дня=#{attempt_str} | сигналы=#{stats['signals_count']} | попытки=#{stats['attempts_count']} " \
          "(исполн.=#{stats['filled_count']}, неисполн.=#{stats['unfilled_count']}, закрыто=#{stats['closed_count']})",
          "  Зависшая сумма: #{Money.rub(s[:stuck_cost])} ₽ (резерв: #{Money.rub(s[:reserved_cost])} ₽) | " \
          "Нереализованный результат (после комиссий): #{unrealized_str} ₽ | " \
          "Реализованный результат: #{Money.rub(s[:realized_net_pnl], signed: true)} ₽"
        ]

        s[:positions].each do |pos|
          lines << format_open_position(pos)
        end
        lines
      end

      def format_open_position(pos)
        mark = pos[:mark_price] ? Money.dump(pos[:mark_price]) : 'н/д'
        pnl = pos[:unrealized_net_pnl] ? "#{Money.rub(pos[:unrealized_net_pnl], signed: true)} ₽" : 'н/д'
        "    • #{pos[:ticker]} #{pos[:lots]}л (#{pos[:shares]} шт): вход=#{Money.dump(pos[:fill_price])}, " \
          "лимит продажи=#{Money.dump(pos[:sell_limit_price])}, себестоимость=#{Money.rub(pos[:buy_total_cost])} ₽, " \
          "тек.=#{mark}, нереал.=#{pnl}"
      end

      def format_event(ev)
        case ev[:type]
        when :buy_filled
          "[#{ev[:variant]}] ВИРТУАЛЬНАЯ ПОКУПКА #{ev[:ticker]} #{ev[:lots]}л @#{Money.dump(ev[:fill_price])} " \
          "(себест. #{Money.rub(ev[:buy_total_cost])} ₽) -> лимит продажи @#{Money.dump(ev[:sell_limit_price])} " \
          "(ожид. чисто #{Money.rub(ev[:expected_net_pnl], signed: true)} ₽)"
        when :buy_unfilled
          "[#{ev[:variant]}] ВИРТУАЛЬНАЯ ПОКУПКА НЕ ИСПОЛНЕНА #{ev[:ticker]} @#{Money.dump(ev[:limit_buy_price])} " \
          "(причина=#{ev[:reason]}, дневная попытка израсходована)"
        when :exit_filled
          assumptions = Array(ev[:assumptions]).join(', ')
          "[#{ev[:variant]}] ВИРТУАЛЬНАЯ ПРОДАЖА #{ev[:ticker]} #{ev[:lots]}л @#{Money.dump(ev[:exit_price])} " \
            "чисто #{Money.rub(ev[:realized_net_pnl], signed: true)} ₽ (источник=#{ev[:fill_source]}; допущения: #{assumptions})"
        when :attempt_recovered_unfilled
          "[#{ev[:variant]}] Снят подвисший резерв #{ev[:ticker]} (#{ev[:reason]}; дневная попытка сохранена)"
        else
          ev.inspect
        end
      end

      private_class_method :format_variant, :format_open_position, :format_event
    end
  end
end
