# frozen_string_literal: true

require_relative 'money'

module TradingLogic
  module Rocket
    # Один виртуальный вариант эксперимента: свой порог роста, кратность объёма и цель выхода.
    # Варианты независимы и не складываются: у каждого свои недельная попытка, потолок и позиции.
    Variant = Struct.new(:key, :label, :growth_pct, :volume_multiple, :target_pct, keyword_init: true) do
      def growth
        Rational(growth_pct.to_s) / 100
      end

      def target
        Rational(target_pct.to_s) / 100
      end

      def volume
        Rational(volume_multiple.to_s)
      end
    end

    VARIANTS = [
      Variant.new(key: 'main', label: 'основной', growth_pct: '1', volume_multiple: '4', target_pct: '1'),
      Variant.new(key: 'sensitive', label: 'чувствительный', growth_pct: '0.75', volume_multiple: '3', target_pct: '0.8'),
      Variant.new(key: 'strict', label: 'строгий', growth_pct: '1.5', volume_multiple: '5', target_pct: '1.5')
    ].freeze

    # Все параметры эксперимента. Значения по умолчанию взяты из ТЗ; остальное — настраиваемые
    # допущения модели, их список и смысл описаны в README (раздел «Ракета»).
    class Config
      DEFAULTS = {
        'ROCKET_FEE_RATE' => '0.003',            # комиссия за сторону (доля суммы), стартовая оценка 0,3%
        'ROCKET_ATTEMPT_BUDGET_RUB' => '500',    # максимум за попытку, с комиссией покупки
        'ROCKET_COST_CEILING_RUB' => '2000',     # потолок себестоимости открытых позиций с резервами
        'ROCKET_CACHE_MAX_AGE_HOURS' => '72',    # свежесть кэшей инструментов и состава IMOEX
        'ROCKET_WINDOW_MINUTES' => '3',          # окно роста и объёма
        'ROCKET_BASELINE_MINUTES' => '60',       # окно «обычного» объёма перед сигнальным окном
        'ROCKET_BASELINE_MIN_SLOTS' => '20',     # минимум минутных слотов базы внутри одной сессии
        'ROCKET_BASELINE_MIN_ACTIVE' => '5',     # минимум минут с торгами в базе
        'ROCKET_MAX_CANDLE_AGE_SEC' => '150',    # допустимая «старость» последней завершённой свечи
        'ROCKET_MAX_REF_GAP_MIN' => '10',        # допустимый разрыв до опорной свечи окна роста
        'ROCKET_MAX_SPREAD_PCT' => '0.2',        # максимальный спред в процентах от середины
        'ROCKET_MAX_CHASE_PCT' => '0.5',         # насколько ask может уйти выше закрытия сигнальной свечи
        'ROCKET_MAX_PULLBACK_PCT' => '0.5',      # насколько ask может откатить ниже закрытия сигнальной свечи
        'ROCKET_BOOK_DEPTH' => '10',             # глубина стакана
        'ROCKET_BOOK_MAX_AGE_SEC' => '30',       # допустимая «старость» стакана
        'ROCKET_FILL_DELAY_SEC' => '2',          # задержка между отправкой и проверкой исполнения
        'ROCKET_EXIT_FILL_MODE' => 'through',    # through: цена пробила лимит; touch: достаточно касания
        'ROCKET_PREFILTER_FACTOR' => '0.5',      # доля порога роста для предварительного отбора по last_prices
        'ROCKET_MAX_CANDLE_CALLS' => '15',       # потолок запросов свечей на кандидатов за запуск
        'ROCKET_SIGNAL_COOLDOWN_MIN' => '10',    # пауза между записями сигналов по одной паре вариант+тикер
        'ROCKET_HISTORY_MINUTES' => '12'         # сколько минут хранить снимки цен для предотбора
      }.freeze

      NUMERIC_KEYS = %w[
        ROCKET_FEE_RATE ROCKET_ATTEMPT_BUDGET_RUB ROCKET_COST_CEILING_RUB ROCKET_MAX_SPREAD_PCT
        ROCKET_MAX_CHASE_PCT ROCKET_MAX_PULLBACK_PCT ROCKET_PREFILTER_FACTOR
      ].freeze
      INTEGER_KEYS = %w[
        ROCKET_CACHE_MAX_AGE_HOURS ROCKET_WINDOW_MINUTES ROCKET_BASELINE_MINUTES ROCKET_BASELINE_MIN_SLOTS
        ROCKET_BASELINE_MIN_ACTIVE ROCKET_MAX_CANDLE_AGE_SEC ROCKET_MAX_REF_GAP_MIN ROCKET_BOOK_DEPTH
        ROCKET_BOOK_MAX_AGE_SEC ROCKET_FILL_DELAY_SEC ROCKET_MAX_CANDLE_CALLS ROCKET_SIGNAL_COOLDOWN_MIN
        ROCKET_HISTORY_MINUTES
      ].freeze

      class Invalid < StandardError; end

      attr_reader :variants, :fee_rate, :attempt_budget, :cost_ceiling, :cache_max_age_hours, :window_minutes,
                  :baseline_minutes, :baseline_min_slots, :baseline_min_active, :max_candle_age_sec,
                  :max_ref_gap_min, :max_spread, :max_chase, :max_pullback, :book_depth, :book_max_age_sec,
                  :fill_delay_sec, :exit_fill_mode, :prefilter_factor, :max_candle_calls, :signal_cooldown_min,
                  :history_minutes, :telegram_enabled, :telegram_bot_token, :telegram_chat_id

      def self.from_env(env = ENV)
        new(env)
      end

      def initialize(env = {})
        values = DEFAULTS.merge(env.to_h.slice(*DEFAULTS.keys).reject { |_k, v| v.to_s.strip.empty? })
        @variants = VARIANTS
        @fee_rate = positive_rational(values, 'ROCKET_FEE_RATE', allow_zero: true)
        @attempt_budget = positive_rational(values, 'ROCKET_ATTEMPT_BUDGET_RUB')
        @cost_ceiling = positive_rational(values, 'ROCKET_COST_CEILING_RUB')
        @max_spread = positive_rational(values, 'ROCKET_MAX_SPREAD_PCT') / 100
        @max_chase = positive_rational(values, 'ROCKET_MAX_CHASE_PCT', allow_zero: true) / 100
        @max_pullback = positive_rational(values, 'ROCKET_MAX_PULLBACK_PCT', allow_zero: true) / 100
        @prefilter_factor = positive_rational(values, 'ROCKET_PREFILTER_FACTOR', allow_zero: true)
        assign_integers(values)
        @exit_fill_mode = parse_exit_mode(values['ROCKET_EXIT_FILL_MODE'])
        assign_telegram(env)
        validate!
      end

      def telegram_ready?
        telegram_enabled && !telegram_bot_token.to_s.empty? && !telegram_chat_id.to_s.empty?
      end

      private

      def assign_integers(values)
        @cache_max_age_hours = integer(values, 'ROCKET_CACHE_MAX_AGE_HOURS')
        @window_minutes = integer(values, 'ROCKET_WINDOW_MINUTES')
        @baseline_minutes = integer(values, 'ROCKET_BASELINE_MINUTES')
        @baseline_min_slots = integer(values, 'ROCKET_BASELINE_MIN_SLOTS')
        @baseline_min_active = integer(values, 'ROCKET_BASELINE_MIN_ACTIVE')
        @max_candle_age_sec = integer(values, 'ROCKET_MAX_CANDLE_AGE_SEC')
        @max_ref_gap_min = integer(values, 'ROCKET_MAX_REF_GAP_MIN')
        @book_depth = integer(values, 'ROCKET_BOOK_DEPTH')
        @book_max_age_sec = integer(values, 'ROCKET_BOOK_MAX_AGE_SEC')
        @fill_delay_sec = integer(values, 'ROCKET_FILL_DELAY_SEC', allow_zero: true)
        @max_candle_calls = integer(values, 'ROCKET_MAX_CANDLE_CALLS')
        @signal_cooldown_min = integer(values, 'ROCKET_SIGNAL_COOLDOWN_MIN', allow_zero: true)
        @history_minutes = integer(values, 'ROCKET_HISTORY_MINUTES')
      end

      # Telegram выключен, пока явно не включён ROCKET_TELEGRAM=1. Токены — свои или общие.
      def assign_telegram(env)
        @telegram_enabled = %w[1 true yes on].include?(env['ROCKET_TELEGRAM'].to_s.strip.downcase)
        @telegram_bot_token = first_present(env['ROCKET_TELEGRAM_BOT_TOKEN'], env['TELEGRAM_BOT_TOKEN'])
        @telegram_chat_id = first_present(env['ROCKET_TELEGRAM_CHAT_ID'], env['TELEGRAM_CHAT_ID'])
      end

      def first_present(*values)
        values.map { |v| v.to_s.strip }.find { |v| !v.empty? }
      end

      def positive_rational(values, key, allow_zero: false)
        number = Money.parse_string(values[key].to_s)
        invalid!(key, values[key]) if number.nil? || number.negative? || (!allow_zero && number.zero?)
        number
      end

      def integer(values, key, allow_zero: false)
        number = Integer(values[key].to_s.strip, 10)
        invalid!(key, values[key]) if number.negative? || (!allow_zero && number.zero?)
        number
      rescue ArgumentError
        invalid!(key, values[key])
      end

      def parse_exit_mode(text)
        mode = text.to_s.strip.downcase
        invalid!('ROCKET_EXIT_FILL_MODE', text) unless %w[through touch].include?(mode)
        mode.to_sym
      end

      def invalid!(key, value)
        raise Invalid, "#{key}=#{value.inspect} is not a valid value"
      end

      def validate!
        invalid!('ROCKET_FEE_RATE', @fee_rate.to_f) if @fee_rate >= Rational(1, 10)
        invalid!('ROCKET_COST_CEILING_RUB', @cost_ceiling.to_f) if @cost_ceiling < @attempt_budget
        invalid!('ROCKET_BASELINE_MINUTES', @baseline_minutes) if @baseline_minutes < @baseline_min_slots
      end
    end
  end
end
