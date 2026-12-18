# frozen_string_literal: true

require 'fileutils'
require 'json'
require 'securerandom'
require_relative 'config'
require_relative 'money'

module TradingLogic
  module Rocket
    # Атомарное хранилище состояния симуляции и неблокирующая межпроцессная блокировка.
    # При повреждении файла состояния падает fail-closed (CorruptedStateError) и никогда
    # не обнуляет недельные ограничения или учёт открытых позиций.
    class StateStore
      SCHEMA_VERSION = 1
      DEFAULT_STATE_PATH = File.expand_path('../../tmp/rocket_state.json', __dir__)
      SCANNER_PATH = File.expand_path('../../tmp/rocket_scanner.json', __dir__)
      DEFAULT_LOCK_PATH = File.expand_path('../../tmp/rocket_strategy.lock', __dir__)

      class Error < StandardError; end
      class LockBusyError < Error; end
      class CorruptedStateError < Error; end

      attr_reader :state_path, :lock_path

      def initialize(state_path: DEFAULT_STATE_PATH, lock_path: DEFAULT_LOCK_PATH, variants: VARIANTS)
        @state_path = state_path
        @lock_path = lock_path
        @variant_keys = variants.map(&:key)
      end

      def with_lock
        FileUtils.mkdir_p(File.dirname(@lock_path))
        File.open(@lock_path, File::RDWR | File::CREAT, 0o600) do |file|
          raise LockBusyError, "rocket lock is busy: #{@lock_path}" unless file.flock(File::LOCK_EX | File::LOCK_NB)

          begin
            yield
          ensure
            file.flock(File::LOCK_UN)
          end
        end
      end

      def load
        return default_state unless File.exist?(@state_path)

        raw = File.read(@state_path)
        raise CorruptedStateError, "state file is empty: #{@state_path}" if raw.strip.empty?

        data = JSON.parse(raw)
        validate_state!(data)
        data
      rescue JSON::ParserError, SystemCallError, IOError => e
        raise CorruptedStateError, "failed to read state #{@state_path}: #{e.class}: #{e.message}"
      end

      def save(state)
        validate_state!(state)
        FileUtils.mkdir_p(File.dirname(@state_path))
        tmp_path = "#{@state_path}.tmp.#{Process.pid}.#{SecureRandom.hex(6)}"
        payload = "#{JSON.pretty_generate(state)}\n"

        File.open(tmp_path, File::WRONLY | File::CREAT | File::EXCL, 0o600) do |file|
          file.write(payload)
          file.flush
          file.fsync
        end
        File.rename(tmp_path, @state_path)
        fsync_directory(File.dirname(@state_path))
        true
      rescue StandardError
        FileUtils.rm_f(tmp_path) if defined?(tmp_path) && tmp_path
        raise
      end

      def default_state
        {
          'schema_version' => SCHEMA_VERSION,
          'mode' => 'virtual_simulation',
          'last_run_minute' => nil,
          'last_run_at' => nil,
          'price_history' => [],
          'variants' => @variant_keys.to_h { |key| [key, default_variant_state] }
        }
      end

      def default_variant_state
        {
          'attempts_by_week' => {},
          'reserved_orders' => [],
          'open_positions' => [],
          'closed_positions' => [],
          'attempts' => [],
          'signal_cooldowns' => {},
          'stats' => {
            'signals_count' => 0,
            'attempts_count' => 0,
            'filled_count' => 0,
            'unfilled_count' => 0,
            'closed_count' => 0
          }
        }
      end

      private

      def validate_state!(data)
        corrupt!('root must be a JSON object') unless data.is_a?(Hash)
        corrupt!("unsupported schema_version=#{data['schema_version'].inspect}") unless data['schema_version'] == SCHEMA_VERSION
        corrupt!('price_history must be an Array') unless data['price_history'].is_a?(Array)
        corrupt!('variants must be a Hash') unless data['variants'].is_a?(Hash)

        @variant_keys.each do |key|
          v_state = data['variants'][key]
          corrupt!("missing variant state for #{key.inspect}") unless v_state.is_a?(Hash)
          validate_variant_state!(key, v_state)
        end
      end

      def validate_variant_state!(key, v_state)
        %w[attempts_by_week signal_cooldowns stats].each do |field|
          corrupt!("variant #{key}.#{field} must be a Hash") unless v_state[field].is_a?(Hash)
        end
        %w[reserved_orders open_positions closed_positions attempts].each do |field|
          corrupt!("variant #{key}.#{field} must be an Array") unless v_state[field].is_a?(Array)
        end

        validate_cost_entries!(key, 'open_positions', v_state['open_positions'], 'buy_total_cost')
        validate_cost_entries!(key, 'reserved_orders', v_state['reserved_orders'], 'reserved_cost')
      end

      def validate_cost_entries!(key, list_name, list, cost_field)
        list.each_with_index do |entry, idx|
          corrupt!("variant #{key}.#{list_name}[#{idx}] must be a Hash") unless entry.is_a?(Hash)

          cost = Money.to_r(entry[cost_field])
          corrupt!("variant #{key}.#{list_name}[#{idx}].#{cost_field} is invalid") unless cost&.positive?
        end
      end

      def corrupt!(message)
        raise CorruptedStateError, "corrupted rocket state (#{@state_path}): #{message}"
      end

      def fsync_directory(dir_path)
        File.open(dir_path, File::RDONLY, &:fsync)
      rescue StandardError
        nil
      end
    end
  end
end
