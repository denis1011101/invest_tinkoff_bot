#!/usr/bin/env ruby
# frozen_string_literal: true

require 'bundler/setup'
require 'dotenv/load'
require 'logger'
require 'optparse'
require_relative '../lib/rocket'
require_relative '../lib/strategy_log_formatter'

options = { report_only: false, verbose: false, signals_only: false }
OptionParser.new do |opts|
  opts.banner = 'Usage: bundle exec ruby bin/rocket_strategy.rb [--report-only | --signals-only] [--verbose]'
  opts.on('--signals-only', 'Scan sensitive signals without simulation or Telegram') { options[:signals_only] = true }
  opts.on('--report-only', 'Print current virtual simulation state without querying broker API') do
    options[:report_only] = true
  end
  opts.on('--verbose', 'Always print the full virtual report even when no events occurred') do
    options[:verbose] = true
  end
end.parse!
abort 'Choose either --signals-only or --report-only' if options[:signals_only] && options[:report_only]
verbose_report = options[:verbose] || %w[1 true yes on].include?(ENV['ROCKET_VERBOSE_REPORT'].to_s.strip.downcase)

log_level_name = ENV.fetch('ROCKET_LOG_LEVEL', ENV.fetch('LOG_LEVEL', 'INFO')).upcase
logger = Logger.new($stdout)
logger.level = Logger.const_defined?(log_level_name) ? Logger.const_get(log_level_name) : Logger::INFO
logger.formatter = TradingLogic::StrategyLogFormatter.new

config = TradingLogic::Rocket::Config.from_env(ENV)
state_path = ENV.fetch('ROCKET_STATE_PATH', TradingLogic::Rocket::StateStore::DEFAULT_STATE_PATH)
lock_path = ENV.fetch('ROCKET_LOCK_PATH', TradingLogic::Rocket::StateStore::DEFAULT_LOCK_PATH)
signal_log_path = ENV.fetch('ROCKET_SIGNAL_LOG_PATH', TradingLogic::Rocket::SignalLog::DEFAULT_PATH)
if options[:signals_only]
  state_path = TradingLogic::Rocket::StateStore::SCANNER_PATH
  signal_log_path = TradingLogic::Rocket::SignalLog::LIVE_PATH
end

state_store = TradingLogic::Rocket::StateStore.new(state_path: state_path, lock_path: lock_path, variants: config.variants)

if options[:report_only]
  begin
    state = state_store.load
    report = TradingLogic::Rocket::Report.build(state: state, config: config, now: Time.now.utc)
    puts TradingLogic::Rocket::Report.format(report)
    exit 0
  rescue TradingLogic::Rocket::StateStore::CorruptedStateError => e
    warn "ERROR: #{e.message}"
    exit 2
  end
end

require 'invest_tinkoff'
require_relative '../lib/broker_tls'

# MoexISS загружает broker_tls до появления класса клиента, поэтому повторяем настройку здесь.
TradingLogic::BrokerTls.apply!

token = ENV.fetch('TINKOFF_TOKEN', nil)
abort('Set TINKOFF_TOKEN for read-only market data access') if token.to_s.strip.empty?

# Только чтение рыночных данных: InvestTinkoff::V2::Client передаётся исключительно в Rocket::MarketData.
# Реальные поручения брокеру (grpc_orders/post_order и т.п.) в коде «Ракеты» отсутствуют.
client = InvestTinkoff::V2::Client.new(token: token, sandbox: false)
market_data = TradingLogic::Rocket::MarketData.new(client, logger: logger)
signal_log = TradingLogic::Rocket::SignalLog.new(path: signal_log_path)
notifier = TradingLogic::Rocket::Notifier.new(config: config) if !options[:signals_only] && config.telegram_ready?

runner = TradingLogic::Rocket::Runner.new(
  market_data: market_data,
  state_store: state_store,
  signal_log: signal_log,
  config: config,
  notifier: notifier,
  signals_only: options[:signals_only],
  market_cache_path: ENV.fetch('ROCKET_MARKET_CACHE_PATH', TradingLogic::MarketCache::CACHE_PATH),
  moex_index_cache_path: ENV.fetch('ROCKET_MOEX_CACHE_PATH', TradingLogic::MoexISS::CACHE_PATH),
  trading_schedule_cache_path: ENV.fetch('ROCKET_SCHEDULE_CACHE_PATH', TradingLogic::Rocket::Runner::DEFAULT_SCHEDULE_CACHE),
  logger: logger
)

begin
  result = runner.run
  case result[:status]
  when :locked, :duplicate_minute, :weekend
    exit 0
  when :ok
    if options[:signals_only]
      logger.info("Rocket sensitive scanner: quotes=#{result[:quotes].size} signals=#{result[:events].size}")
    elsif verbose_report || !result[:events].empty?
      report = TradingLogic::Rocket::Report.build(
        state: result[:state],
        config: config,
        now: result[:now],
        quotes: result[:quotes],
        events: result[:events]
      )
      puts TradingLogic::Rocket::Report.format(report)
    else
      logger.info(TradingLogic::Rocket::Report.compact_summary(result, config: config))
    end
    exit 0
  end
rescue TradingLogic::Rocket::StateStore::CorruptedStateError => e
  logger.error("Rocket failed closed on corrupted state: #{e.message}")
  warn "ERROR: #{e.message}"
  exit 2
rescue StandardError => e
  logger.error("Rocket unexpected error: #{e.class}: #{e.message}")
  warn "ERROR: #{e.class}: #{e.message}"
  exit 1
end
