# frozen_string_literal: true

require 'date'
require 'time'
require_relative '../utils'

module TradingLogic
  module Rocket
    # Время симуляции. Москва без перехода на летнее время, поэтому фиксированный +03:00 точен.
    module Clock
      MSK = '+03:00'
      MINUTE = 60

      module_function

      def msk(time)
        time.getlocal(MSK)
      end

      # Календарный день по Москве (ключ дневной попытки).
      def day_key(time)
        msk(time).to_date.iso8601
      end

      # Суббота и воскресенье по Москве: «Ракета» не работает в выходные.
      def weekend?(time)
        msk(time).to_date.cwday >= 6
      end

      # Понедельник календарной недели по Москве.
      def week_key(time)
        date = msk(time).to_date
        (date - (date.cwday - 1)).iso8601
      end

      def minute_key(time)
        msk(time).strftime('%Y-%m-%dT%H:%M%:z')
      end

      def iso8601(time)
        utc = time.utc
        utc.subsec.zero? ? utc.iso8601 : utc.iso8601(3)
      end

      def floor_minute(time)
        Time.at(time.to_i / MINUTE * MINUTE).utc
      end

      def ceil_minute(time)
        floored = floor_minute(time)
        floored == time ? floored : floored + MINUTE
      end

      def minutes_of_day(time)
        utc = time.utc
        (utc.hour * 60) + utc.min
      end

      # Сессии акций MOEX (те же сегменты, что у оценки доли дневного объёма) в UTC-минутах.
      def segments
        Utils::SESSION_SEGMENTS
      end

      def in_session?(time)
        return false if weekend?(time)

        minutes = minutes_of_day(time)
        segments.any? { |seg| minutes >= seg[:from] && minutes < seg[:to] }
      end

      # Начало сессии (Time, UTC), внутри которой целиком лежит окно [from, to]; nil, если окно
      # попадает на выходной по Москве, пересекает паузу между сессиями или выходит за их границы.
      def session_start_for_window(from, to)
        return nil if weekend?(from) || weekend?(to)
        return nil unless from.utc.to_date == to.utc.to_date

        low = minutes_of_day(from)
        high = minutes_of_day(to)
        seg = segments.find { |s| low >= s[:from] && high <= s[:to] }
        return nil unless seg

        day_start = Time.utc(from.utc.year, from.utc.month, from.utc.day)
        day_start + (seg[:from] * MINUTE)
      end

      # Могли ли в интервале (from, to] идти торги (пн–пт по Москве) — чтобы не ходить за свечами
      # ночью и в выходные.
      def session_possible?(from, to)
        return false if to <= from

        first = from.utc.to_date
        last = to.utc.to_date
        return true if (last - first) > 10

        (first..last).any? do |date|
          day_start = Time.utc(date.year, date.month, date.day)
          segments.any? do |seg|
            seg_from = day_start + (seg[:from] * MINUTE)
            seg_to = day_start + (seg[:to] * MINUTE)
            !weekend?(seg_from) && seg_from < to && seg_to > from
          end
        end
      end
    end
  end
end
