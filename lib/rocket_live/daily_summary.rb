# frozen_string_literal: true

require 'json'
require 'time'
require_relative '../rocket/config'
require_relative '../rocket/market_data'
require_relative '../rocket/money'
require_relative '../rocket/signal_log'
require_relative 'state'

module TradingLogic
  module RocketLive
    # Сводка по боевой стратегии «Ракета» (sensitive, до 500 ₽/день, пн–пт) для ежедневного
    # торгового отчёта. Читает журнал состояния rocket-once.json и сигналы rocket_live_signals.jsonl;
    # сделки «Ракеты» уже входят в общие операции брокера и не дублируют их итоги.
    class DailySummary
      ACTIVE_PHASES = %w[buying holding selling].freeze

      def initialize(state_path: State::PATH,
                     signal_log_path: Rocket::SignalLog::LIVE_PATH,
                     fee_rate: Rocket::Config.from_env.fee_rate,
                     logger: nil)
        @state_path = state_path
        @signal_log_path = signal_log_path
        @fee_rate = fee_rate
        @logger = logger
      end

      def active_figis
        return [] unless @state_path && File.exist?(@state_path)

        data = State.new(@state_path).read
        ACTIVE_PHASES.include?(data['phase']) && !data['figi'].to_s.empty? ? [data['figi']] : []
      rescue StandardError
        []
      end

      def build_with_client(client:, from:, to:, current: true)
        quotes = if current && !(figis = active_figis).empty?
                   Rocket::MarketData.new(client, logger: @logger).last_prices(figis)
                 else
                   {}
                 end
        build(from: from, to: to, current: current, quotes_by_figi: quotes)
      end

      def build(from:, to:, current: true, quotes_by_figi: {})
        return nil unless @state_path && File.exist?(@state_path)

        data = State.new(@state_path).read
        signals_total, signals_eligible = count_signals(from: from, to: to)
        all_trades = collect_trades(data)
        window_stats = summarize_window(all_trades, from: from, to: to)

        result = {
          ok: true, mode: 'live', current: current,
          signals_24h: signals_total, eligible_signals_24h: signals_eligible
        }.merge(window_stats)
        return result unless current

        result.merge(summarize_current(data, all_trades, quotes_by_figi: quotes_by_figi))
      rescue StandardError => e
        @logger&.warn("rocket live daily summary unavailable: #{e.class}: #{e.message}")
        { ok: false, reason: :state_unavailable }
      end

      def self.format(summary)
        return [] unless summary
        return ['', '🚀 Ракета (боевая): н/д (состояние недоступно).'] unless summary[:ok]

        lines = ['', '🚀 Ракета (боевая, sensitive до 500 ₽/день, пн–пт):']
        lines << format_window_line(summary)
        summary[:events_24h].each { |ev| lines << format_event_line(ev) }
        lines << format_current_line(summary) if summary[:current]
        lines
      end

      def self.format_window_line(s)
        sig_part = "сигналов #{s[:signals_24h]} (подход. #{s[:eligible_signals_24h]})"
        trades_part = if s[:buys_24h].zero? && s[:sells_24h].zero?
                        "сделок 0#{" (неисп. #{s[:unfilled_24h]})" if s[:unfilled_24h].positive?}"
                      else
                        extra = []
                        extra << "неисп. #{s[:unfilled_24h]}" if s[:unfilled_24h].positive?
                        extra << "оценка #{signed_rub(s[:est_realized_24h])} ₽" if s[:sells_24h].positive?
                        extra << 'учтены в сделках выше'
                        "покупок #{s[:buys_24h]} / продаж #{s[:sells_24h]} (#{extra.join(', ')})"
                      end
        "За 24ч: #{sig_part} | #{trades_part}"
      end

      def self.format_event_line(ev)
        case ev[:kind]
        when 'closed'
          "- #{ev[:ticker]} ×#{ev[:lots]}л: BUY @ #{ev[:fill]} -> SELL @ #{ev[:exit_price]} (оценка #{signed_rub(ev[:est_net_pnl])} ₽)"
        when 'buy'
          "- BUY #{ev[:ticker]} ×#{ev[:lots]}л @ #{ev[:fill] || ev[:limit]} (цель #{ev[:target] || 'н/д'})"
        when 'unfilled'
          "- UNFILLED #{ev[:ticker]} ×#{ev[:lots]}л @ #{ev[:limit]}"
        else
          "- #{ev[:kind]} #{ev[:ticker]}"
        end
      end

      def self.format_current_line(s)
        status = format_status_part(s)
        totals = "всего закрыто: #{s[:closed_total]}"
        totals += " (оценка #{signed_rub(s[:est_realized_total])} ₽)" if s[:closed_total].positive?
        totals += ", неисп.: #{s[:unfilled_total]}" if s[:unfilled_total].positive?
        "#{status} | #{totals}"
      end

      def self.format_status_part(s)
        pos = s[:active_position]
        case s[:phase]
        when 'armed'
          'Статус: ждёт сигнал'
        when 'buying'
          "Статус: покупка #{pos[:ticker]} ×#{pos[:lots]}л @ #{pos[:limit]}"
        when 'holding', 'selling'
          unreal = pos[:unrealized_net_pnl].nil? ? 'н/д' : "#{signed_rub(pos[:unrealized_net_pnl])} ₽"
          "Позиция: #{pos[:ticker]} ×#{pos[:lots]}л, вход #{pos[:fill]}, цель #{pos[:target]}, " \
            "себест. #{plain_rub(pos[:cost])} ₽, нереал. #{unreal}"
        when 'closed', 'unfilled'
          "Статус: дневная попытка завершена (#{s[:phase]})"
        else
          "Статус: #{s[:phase]}"
        end
      end

      def self.plain_rub(value)
        Kernel.format('%.2f', value.to_f)
      end

      def self.signed_rub(value)
        num = value.to_f
        "#{'+' if num.positive?}#{Kernel.format('%.2f', num)}"
      end

      private

      def collect_trades(data)
        history = Array(data['history']).grep(Hash)
        current_trade = data['phase'] == 'armed' ? [] : [data]
        history + current_trade
      end

      def summarize_window(trades, from:, to:)
        buys = 0
        sells = 0
        unfilled = 0
        realized = Rational(0)
        events = []

        trades.each do |t|
          sub_in = in_window?(t['submitted_at'], from, to)
          close_in = in_window?(t['closed_at'], from, to)

          if t['phase'] == 'unfilled'
            if close_in || sub_in
              unfilled += 1
              events << { kind: 'unfilled', ticker: t['ticker'], lots: t['lots'].to_i, limit: t['limit'] }
            end
            next
          end

          buys += 1 if sub_in
          if t['phase'] == 'closed' && close_in
            sells += 1
            pnl = estimate_closed_pnl(t)
            realized += pnl if pnl
            events << {
              kind: 'closed', ticker: t['ticker'], lots: t['lots'].to_i,
              fill: t['fill'], exit_price: t['exit_price'] || t['target'],
              est_net_pnl: pnl&.round(2)&.to_f
            }
          elsif sub_in
            events << { kind: 'buy', ticker: t['ticker'], lots: t['lots'].to_i,
                        fill: t['fill'], limit: t['limit'], target: t['target'] }
          end
        end

        { buys_24h: buys, sells_24h: sells, unfilled_24h: unfilled,
          est_realized_24h: realized.round(2).to_f, events_24h: events }
      end

      def summarize_current(data, all_trades, quotes_by_figi:)
        closed = all_trades.select { |t| t['phase'] == 'closed' }
        unfilled = all_trades.count { |t| t['phase'] == 'unfilled' }
        realized_total = closed.sum(Rational(0)) { |t| estimate_closed_pnl(t) || Rational(0) }

        {
          phase: data['phase'],
          active_position: build_active_position(data, quotes_by_figi: quotes_by_figi),
          closed_total: closed.size,
          unfilled_total: unfilled,
          est_realized_total: realized_total.round(2).to_f
        }
      end

      def build_active_position(data, quotes_by_figi:)
        return nil unless ACTIVE_PHASES.include?(data['phase'])

        cost = Rocket::Money.to_r(data['cost'])
        shares = data['remaining'].to_i * data['lot'].to_i
        quote = quotes_by_figi[data['figi']]
        mark = Rocket::Money.to_r(quote.is_a?(Hash) ? quote[:price] : quote)
        unreal = if mark&.positive? && shares.positive? && cost
                   gross = mark * shares
                   (gross - Rocket::Money.fee(gross, @fee_rate) - cost).round(2).to_f
                 end

        {
          ticker: data['ticker'], figi: data['figi'], lots: data['remaining'].to_i,
          limit: data['limit'], fill: data['fill'], target: data['target'],
          cost: cost&.round(2)&.to_f, mark_price: mark&.round(4)&.to_f, unrealized_net_pnl: unreal
        }
      end

      def estimate_closed_pnl(trade)
        exit_p = Rocket::Money.to_r(trade['exit_price'] || trade['target'])
        cost = Rocket::Money.to_r(trade['cost'])
        shares = trade['lots'].to_i * (trade['lot'] || 1).to_i
        return nil unless exit_p&.positive? && cost&.positive? && shares.positive?

        gross = exit_p * shares
        gross - Rocket::Money.fee(gross, @fee_rate) - cost
      end

      def count_signals(from:, to:)
        total = 0
        eligible = 0
        return [total, eligible] unless @signal_log_path && File.file?(@signal_log_path)

        File.foreach(@signal_log_path) do |line|
          next if line.strip.empty?

          row = JSON.parse(line)
          next unless row.is_a?(Hash) && row['mode'] == 'market_signal' && row['variant'] == 'sensitive'
          next unless in_window?(row['recorded_at'], from, to)

          total += 1
          eligible += 1 if row['eligible_for_attempt'] == true && row['skip_reason'].nil?
        rescue JSON::ParserError
          next
        end
        [total, eligible]
      rescue SystemCallError, IOError
        [total, eligible]
      end

      def in_window?(raw_ts, from, to)
        return false if raw_ts.to_s.strip.empty?

        ts = Time.parse(raw_ts.to_s).utc
        from <= ts && ts < to
      rescue ArgumentError
        false
      end
    end
  end
end
