# frozen_string_literal: true

require 'fileutils'
require 'json'

module TradingLogic
  module Rocket
    # Журнал всех подходящих сигналов (JSONL), ведётся отдельно от виртуальных попыток покупки.
    class SignalLog
      DEFAULT_PATH = File.expand_path('../../logs/rocket_signals.jsonl', __dir__)
      LIVE_PATH = File.expand_path('../../logs/rocket_live_signals.jsonl', __dir__)

      attr_reader :path

      def initialize(path: DEFAULT_PATH)
        @path = path
      end

      def append(record)
        return false if @path.to_s.empty?

        FileUtils.mkdir_p(File.dirname(@path))
        line = "#{JSON.generate(record)}\n"
        File.open(@path, File::WRONLY | File::CREAT | File::APPEND, 0o600) do |file|
          file.write(line)
          file.flush
        end
        true
      end
    end
  end
end
