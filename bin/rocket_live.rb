#!/usr/bin/env ruby
# frozen_string_literal: true

require 'bundler/setup'
require 'dotenv/load'
require_relative '../lib/rocket_live/state'

live = TradingLogic::RocketLive
store = live::State.new
case ARGV
when [], ['--status']
  unless File.exist?(live::State::PATH)
    puts 'Rocket live disabled'
    exit
  end
  fields = %w[phase armed_at ticker lots remaining limit cost fill target exit_price buy_day_msk submitted_at closed_at]
  data = store.read
  summary = data.slice(*fields).merge('history_count' => Array(data['history']).size)
  puts JSON.generate(summary)
  exit
when ['--arm-sensitive-once-500'], ['--run'], ['--check']
  # Only the systemd worker may use --run, and only on an explicitly armed ledger.
else
  abort 'Usage: rocket_live.rb [--status|--check|--arm-sensitive-once-500|--run]'
end

def acquire_strategy_lock(lock)
  # The main scan often lasts past second 15. Give it priority and leave
  # time for a fresh book and broker checks before the service timeout.
  deadline = Process.clock_gettime(Process::CLOCK_MONOTONIC) + 15
  until lock.flock(File::LOCK_EX | File::LOCK_NB)
    if Process.clock_gettime(Process::CLOCK_MONOTONIC) >= deadline
      abort 'Main strategy busy' unless ARGV == ['--run']

      puts 'Rocket live skipped, main strategy busy'
      exit
    end
    sleep 0.25
  end
end

def load_live_signals(data, now_utc)
  path = TradingLogic::Rocket::SignalLog::LIVE_PATH
  rows = File.file?(path) ? File.readlines(path).last(44).map { |line| JSON.parse(line) } : []
  return rows if rows.any? { |r| TradingLogic::RocketLive::Entry.fresh?(r, data, now_utc) }

  puts 'Rocket live armed, waiting for a new sensitive signal'
  nil
end

File.open('/tmp/current_strategy.lock', File::RDWR | File::CREAT, 0o600) do |lock|
  acquire_strategy_lock(lock)
  require_relative '../lib/rocket_live/worker'
  daily_mode = %w[1 true yes on].include?(ENV['ROCKET_LIVE_DAILY'].to_s.strip.downcase)
  now_utc = Time.now.utc
  rows = []
  if ARGV == ['--run']
    abort 'Live service disabled' unless ENV['ROCKET_LIVE_ONCE'] == 'sensitive-500'
    exit if TradingLogic::Rocket::Clock.weekend?(now_utc)

    data = store.read
    if live::Worker::TERMINAL.include?(data['phase'])
      last_day = store.last_activity_day_msk(data)
      exit unless daily_mode && last_day && TradingLogic::Rocket::Clock.day_key(now_utc) > last_day

      data = store.rearm_next_day!(data, now_utc)
      puts "Rocket live rearmed for weekday #{TradingLogic::Rocket::Clock.day_key(now_utc)} (MSK)"
    end
    if data['phase'] == 'armed'
      rows = load_live_signals(data, now_utc)
      exit unless rows
    end
  end

  require_relative '../lib/rocket_live/broker'
  broker = live::Broker.new(token: ENV.fetch('TINKOFF_TOKEN'), sandbox: false)
  market = TradingLogic::Rocket::MarketData.new(broker)
  if ARGV == ['--run']
    live::Worker.new(store: store, broker: broker, market: market, daily: daily_mode).run(rows)
  else
    id = broker.account
    abort 'Automatic orders disabled' unless ENV['AUTO_CONFIRM'] == '1' && ENV.fetch('SHADOW_BUYS', '0') == '0'
    abort 'Universe unavailable' unless TradingLogic::Rocket::Universe.load[:ok]

    positions = TradingLogic::StrategyHelpers.load_positions_snapshot(broker, id)
    cash = TradingLogic::StrategyHelpers.available_currency_amount(positions, currency: 'rub')
    puts "Rocket sensitive one shot, 500 RUB including fees, free RUB=#{cash.round(2)}"
    store.arm!(id, Time.now.utc) if ARGV == ['--arm-sensitive-once-500']
  end
end
