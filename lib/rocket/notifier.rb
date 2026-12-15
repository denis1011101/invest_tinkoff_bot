# frozen_string_literal: true

require_relative '../telegram_helper'
require_relative 'report'

module TradingLogic
  module Rocket
    # Опциональные уведомления в Telegram (выключены по умолчанию; включаются только ROCKET_TELEGRAM=1).
    # Каждое сообщение явно маркируется как виртуальная симуляция.
    class Notifier
      include TradingLogic::TelegramHelper

      def initialize(config:)
        @config = config
      end

      def notify(result)
        return false unless @config.telegram_ready?

        report = Report.build(
          state: result[:state],
          config: @config,
          now: result[:now],
          quotes: result[:quotes],
          events: result[:events]
        )
        text = escape_md(Report.format(report))
        send_telegram(
          bot_token: @config.telegram_bot_token,
          chat_id: @config.telegram_chat_id,
          text: text,
          disable_link_preview: true
        )
      end
    end
  end
end
