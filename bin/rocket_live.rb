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
  puts JSON.generate(store.read.slice('phase', 'armed_at', 'ticker', 'lots', 'remaining', 'limit', 'cost', 'fill', 'target', 'submitted_at'))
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

File.open('/tmp/current_strategy.lock', File::RDWR | File::CREAT, 0o600) do |lock|
  acquire_strategy_lock(lock)
  require_relative '../lib/rocket_live/worker'
  rows = []
  if ARGV == ['--run']
    abort 'Live service disabled' unless ENV['ROCKET_LIVE_ONCE'] == 'sensitive-500'
    data = store.read
    exit if live::Worker::TERMINAL.include?(data['phase'])
    if data['phase'] == 'armed'
      path = TradingLogic::Rocket::SignalLog::DEFAULT_PATH
      rows = File.readlines(path).last(44).map { |line| JSON.parse(line) } if File.file?(path)
      unless rows.any? { |r| live::Entry.fresh?(r, data, Time.now.utc) }
        puts 'Rocket live armed, waiting for a new sensitive signal'
        exit
      end
    end
  end

  require_relative '../lib/rocket_live/broker'
  broker = live::Broker.new(token: ENV.fetch('TINKOFF_TOKEN'), sandbox: false)
  market = TradingLogic::Rocket::MarketData.new(broker)
  if ARGV == ['--run']
    live::Worker.new(store: store, broker: broker, market: market).run(rows)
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
