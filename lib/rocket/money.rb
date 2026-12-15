# frozen_string_literal: true

module TradingLogic
  module Rocket
    # Денежная арифметика симуляции на Rational: комиссии, шаг цены и итоговый результат
    # не должны зависеть от погрешностей float. Наружу (JSON, отчёты) значения уходят строками.
    module Money
      SCALE = 1_000_000_000
      KOPECK = Rational(1, 100)

      module_function

      # Приводит число/строку/Quotation (protobuf или Hash из REST) к Rational. Мусор -> nil.
      def to_r(value)
        case value
        when nil then nil
        when Rational then value
        when Integer then Rational(value)
        when Float then value.finite? ? Rational((value * SCALE).round, SCALE) : nil
        when String then parse_string(value)
        else from_quotation(value)
        end
      end

      def parse_string(text)
        Rational(text.strip)
      rescue ArgumentError, TypeError, ZeroDivisionError
        nil
      end

      # Quotation/MoneyValue: units (int64, в REST приходит строкой) + nano (1e-9).
      def from_quotation(quotation)
        units = field(quotation, :units)
        nano = field(quotation, :nano)
        return nil if units.nil? && nano.nil?

        Rational(Integer(units || 0)) + Rational(Integer(nano || 0), SCALE)
      rescue ArgumentError, TypeError
        nil
      end

      def field(object, name)
        if object.is_a?(Hash)
          object[name.to_s] || object[name.to_sym]
        elsif object.respond_to?(name)
          object.public_send(name)
        end
      end

      # Rational -> точная десятичная строка (до 9 знаков, без хвоста нулей).
      def dump(value)
        return nil if value.nil?

        scaled = (value * SCALE).round
        whole, fraction = scaled.abs.divmod(SCALE)
        text = format('%s%d.%09d', scaled.negative? ? '-' : '', whole, fraction)
        text.sub(/0+\z/, '').sub(/\.\z/, '')
      end

      # Комиссия за сторону: округляем вверх до копеек — консервативно для результата.
      def fee(amount, rate)
        ceil_kopecks(amount * rate)
      end

      def ceil_kopecks(value)
        Rational((value * 100).ceil, 100)
      end

      def ceil_to_tick(price, tick)
        Rational((price / tick).ceil) * tick
      end

      def floor_to_tick(price, tick)
        Rational((price / tick).floor) * tick
      end

      def on_tick?(price, tick)
        (price / tick).denominator == 1
      end

      # Для отчётов: «+12.34» / «-0.50». Копейки округляем к ближайшей.
      def rub(value, signed: false)
        return 'н/д' if value.nil?

        text = format('%.2f', value.round(2).to_f)
        signed && value.positive? ? "+#{text}" : text
      end
    end
  end
end
