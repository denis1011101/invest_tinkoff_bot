# frozen_string_literal: true

require 'json'
require 'time'
require_relative 'config'
require_relative 'ledger'
require_relative 'market_data'
require_relative 'money'
require_relative 'signal_log'
require_relative 'state_store'

module TradingLogic
  module Rocket
    # Сводка по виртуальной симуляции «Ракета» для ежедневного торгового отчёта.
    # Читает только состояние и журнал сигналов «Ракеты»; никогда не смешивает
    # виртуальные сделки с реальными операциями брокера и не складывает варианты.
    class DailySummary
      def initialize(state_path: StateStore::DEFAULT_STATE_PATH,
                     signal_log_path: SignalLog::DEFAULT_PATH,
                     config: Config.from_env,
                     logger: nil)
        @state_path = state_path
        @signal_log_path = signal_log_path
        @config = config
        @logger = logger
      end

      def open_figis
        return [] unless @state_path && File.exist?(@state_path)

        state = StateStore.new(state_path: @state_path, variants: @config.variants).load
        @config.variants.flat_map { |v| state['variants'][v.key]['open_positions'].map { |p| p['figi'] } }.uniq
      rescue StateStore::CorruptedStateError, StandardError
        []
      end

      def build_with_client(client:, from:, to:, current: true)
        quotes = if current && !(figis = open_figis).empty?
                   MarketData.new(client, logger: @logger).last_prices(figis)
                 else
                   {}
                 end
        build(from: from, to: to, current: current, quotes_by_figi: quotes)
      end

      def build(from:, to:, current: true, quotes_by_figi: {})
        return nil unless @state_path && File.exist?(@state_path)

        state = StateStore.new(state_path: @state_path, variants: @config.variants).load
        signals_counts = count_signals_in_window(from: from, to: to)
        effective_quotes = current ? Ledger.latest_quotes_from_history(state).merge(quotes_by_figi) : {}

        variants = @config.variants.map do |variant|
          build_variant(variant, state['variants'][variant.key],
                        signals_24h: signals_counts[variant.key],
                        from: from, to: to, current: current, quotes: effective_quotes)
        end

        { ok: true, mode: 'virtual_simulation', current: current, variants: variants }
      rescue StateStore::CorruptedStateError, StandardError => e
        @logger&.warn("rocket daily summary unavailable: #{e.class}: #{e.message}")
        { ok: false, reason: :state_unavailable }
      end

      def self.format(summary)
        return [] unless summary
        return ['', '🚀 Ракета (виртуально): н/д (состояние недоступно).'] unless summary[:ok]

        lines = ['', '🚀 Ракета (виртуально, без реальных сделок; варианты независимы):']
        events = []
        summary[:variants].each do |v|
          lines << format_variant_line(v, current: summary[:current])
          events.concat(v[:events_24h])
        end

        unless events.empty?
          lines << 'События Ракеты за 24ч (виртуально):'
          events.sort_by { |e| e[:at].to_s }.each { |ev| lines << format_event_line(ev) }
        end
        lines
      end

      def self.format_variant_line(v, current:)
        spec = "#{v[:growth_pct]}%/x#{v[:volume_multiple]}/+#{v[:target_pct]}%"
        day_part = format_window_part(v)
        return "• #{v[:key]} (#{spec}): за 24ч #{day_part}" unless current

        open_part = format_open_part(v)
        total_part = "всего реал. #{signed_rub(v[:realized_total])} ₽"
        "• #{v[:key]} (#{spec}): за 24ч #{day_part} | #{open_part} | #{total_part}"
      end

      def self.format_window_part(v)
        parts = ["сигн. #{v[:signals_24h]}", "поп. #{v[:attempts_24h]}"]
        details = []
        details << "исп. #{v[:filled_24h]}" if v[:filled_24h].positive?
        details << "неисп. #{v[:unfilled_24h]}" if v[:unfilled_24h].positive?
        details << "закр. #{v[:closed_24h]}" if v[:closed_24h].positive?
        details << "реал. #{signed_rub(v[:realized_24h])} ₽" if v[:closed_24h].positive?
        parts << "(#{details.join(', ')})" unless details.empty?
        parts.join(' ')
      end

      def self.format_open_part(v)
        if v[:open_count].zero?
          return "открыто 0 (#{plain_rub(v[:stuck_cost])} ₽)" unless v[:reserved_cost].positive?

          return "открыто 0 (резерв #{plain_rub(v[:reserved_cost])} ₽)"
        end

        unreal = v[:unrealized_net_pnl].nil? ? 'н/д' : "#{signed_rub(v[:unrealized_net_pnl])} ₽"
        "открыто #{v[:open_count]} (#{plain_rub(v[:stuck_cost])} ₽, нереал. #{unreal})"
      end

      def self.format_event_line(ev)
        case ev[:kind]
        when 'buy'
          "- [#{ev[:variant]}] BUY #{ev[:ticker]} ×#{ev[:lots]}л @ #{ev[:price]} (лимит #{ev[:sell_limit]})"
        when 'unfilled'
          "- [#{ev[:variant]}] UNFILLED #{ev[:ticker]} (#{ev[:reason]})"
        when 'sell'
          "- [#{ev[:variant]}] SELL #{ev[:ticker]} ×#{ev[:lots]}л @ #{ev[:price]} (#{signed_rub(ev[:net_pnl])} ₽)"
        else
          "- [#{ev[:variant]}] #{ev[:kind]} #{ev[:ticker]}"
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

      def build_variant(variant, v_state, signals_24h:, from:, to:, current:, quotes:)
        attempts = v_state['attempts'].select { |a| in_window?(a['submitted_at'], from, to) }
        closed = v_state['closed_positions'].select { |c| in_window?(c['exited_at'], from, to) }
        filled = attempts.select { |a| %w[filled partial_fill].include?(a['status']) }
        unfilled = attempts.select { |a| a['status'] == 'unfilled' }
        realized_24h = closed.sum(Rational(0)) { |c| Money.to_r(c['realized_net_pnl']) || Rational(0) }

        base = {
          key: variant.key, label: variant.label, growth_pct: variant.growth_pct,
          volume_multiple: variant.volume_multiple, target_pct: variant.target_pct,
          signals_24h: signals_24h, attempts_24h: attempts.size,
          filled_24h: filled.size, unfilled_24h: unfilled.size,
          closed_24h: closed.size, realized_24h: realized_24h.round(2).to_f,
          events_24h: build_events(variant.key, filled, unfilled, closed)
        }
        return base unless current

        summary = Ledger.unrealized_summary(v_state, quotes_by_figi: quotes, fee_rate: @config.fee_rate)
        base.merge(
          open_count: v_state['open_positions'].size,
          stuck_cost: summary[:stuck_cost].round(2).to_f,
          reserved_cost: summary[:reserved_cost].round(2).to_f,
          unrealized_net_pnl: summary[:unrealized_net_pnl]&.round(2)&.to_f,
          realized_total: summary[:realized_net_pnl].round(2).to_f,
          closed_total: v_state['closed_positions'].size
        )
      end

      def build_events(variant_key, filled, unfilled, closed)
        buy_events = filled.map do |a|
          {
            at: a['resolved_at'] || a['submitted_at'], kind: 'buy', variant: variant_key,
            ticker: a['ticker'], lots: a['filled_lots'].to_i, price: a['fill_price'],
            sell_limit: a['sell_limit_price']
          }
        end
        unfilled_events = unfilled.map do |a|
          {
            at: a['resolved_at'] || a['submitted_at'], kind: 'unfilled', variant: variant_key,
            ticker: a['ticker'], reason: a['reason'] || 'unfilled'
          }
        end
        sell_events = closed.map do |c|
          {
            at: c['exited_at'], kind: 'sell', variant: variant_key,
            ticker: c['ticker'], lots: c['lots'].to_i, price: c['exit_price'],
            net_pnl: (Money.to_r(c['realized_net_pnl']) || Rational(0)).round(2).to_f
          }
        end
        buy_events + unfilled_events + sell_events
      end

      def count_signals_in_window(from:, to:)
        counts = Hash.new(0)
        return counts unless @signal_log_path && File.file?(@signal_log_path)

        File.foreach(@signal_log_path) do |line|
          next if line.strip.empty?

          row = JSON.parse(line)
          next unless row.is_a?(Hash) && row['mode'] == 'virtual_simulation'
          next unless in_window?(row['recorded_at'], from, to)

          counts[row['variant'].to_s] += 1
        rescue JSON::ParserError
          next
        end
        counts
      rescue SystemCallError, IOError
        counts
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
