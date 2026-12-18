# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'spec_helper'
require_relative '../../lib/rocket'

RSpec.describe TradingLogic::Rocket::Runner do
  def make_candle(time:, close:, volume:, high: nil, complete: true)
    TradingLogic::Rocket::Candle.new(
      time: time,
      open: TradingLogic::Rocket::Money.to_r(close),
      high: TradingLogic::Rocket::Money.to_r(high || close),
      low: TradingLogic::Rocket::Money.to_r(close),
      close: TradingLogic::Rocket::Money.to_r(close),
      volume: volume,
      complete: complete
    )
  end

  def make_book(figi:, bid:, ask:, ts:, bid_qty: 50, ask_qty: 50, limit_up: 500)
    TradingLogic::Rocket::OrderBook.new(
      figi: figi,
      bids: [TradingLogic::Rocket::BookLevel.new(price: TradingLogic::Rocket::Money.to_r(bid), quantity: bid_qty)],
      asks: [TradingLogic::Rocket::BookLevel.new(price: TradingLogic::Rocket::Money.to_r(ask), quantity: ask_qty)],
      limit_up: TradingLogic::Rocket::Money.to_r(limit_up),
      orderbook_ts: ts
    )
  end

  def make_info(ticker:, figi:, lot: 1, tick: '0.01', status: 'SECURITY_TRADING_STATUS_NORMAL_TRADING')
    TradingLogic::Rocket::InstrumentInfo.new(
      ticker: ticker, figi: figi, uid: "uid-#{ticker}", lot: lot, currency: 'rub', class_code: 'TQBR',
      exchange: 'MOEX', min_price_increment: TradingLogic::Rocket::Money.to_r(tick),
      api_trade_available: true, buy_available: true, sell_available: true, trading_status: status
    )
  end

  def spike_candles(now:, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 50)
    end_min = TradingLogic::Rocket::Clock.floor_minute(now)
    candles = []
    60.times do |i|
      t = end_min - ((63 - i) * 60)
      candles << make_candle(time: t, close: base_price, volume: base_vol)
    end
    candles << make_candle(time: end_min - 180, close: base_price + 0.3, volume: spike_vol)
    candles << make_candle(time: end_min - 120, close: base_price + 0.7, volume: spike_vol)
    candles << make_candle(time: end_min - 60, close: spike_close, volume: spike_vol)
    candles
  end

  def write_fresh_caches(dir, now:, tickers:, prices: {}, lots: {})
    market_path = File.join(dir, 'market_cache.json')
    moex_path = File.join(dir, 'moex_cache.json')
    ts = (now - 1800).utc.iso8601
    market_rows = tickers.map do |t|
      {
        'ticker' => t, 'figi' => "FIGI_#{t}", 'class_code' => 'TQBR', 'currency' => 'rub',
        'lot' => lots.fetch(t, 1), 'price' => prices.fetch(t, 100.0),
        'api_trade_available_flag' => true, 'buy_available_flag' => true, 'sell_available_flag' => true
      }
    end
    File.write(market_path, JSON.generate('updated_at' => ts, 'instruments' => market_rows))
    File.write(moex_path, JSON.generate('updated_at' => ts, 'index' => 'IMOEX', 'instruments' => tickers.map { |t| { 'secid' => t } }))
    [market_path, moex_path]
  end

  def build_env(dir, now:, market_data:, config: nil, notifier: nil, tickers: ['AAA'], prices: {}, lots: {}, signals_only: false)
    market_path, moex_path = write_fresh_caches(dir, now: now, tickers: tickers, prices: prices, lots: lots)
    cfg = config || TradingLogic::Rocket::Config.new('ROCKET_FILL_DELAY_SEC' => '0')
    store = TradingLogic::Rocket::StateStore.new(
      state_path: File.join(dir, 'rocket_state.json'),
      lock_path: File.join(dir, 'rocket.lock'),
      variants: cfg.variants
    )
    signal_log = TradingLogic::Rocket::SignalLog.new(path: File.join(dir, 'signals.jsonl'))
    clock_time = now
    runner = described_class.new(
      market_data: market_data,
      state_store: store,
      signal_log: signal_log,
      config: cfg,
      notifier: notifier,
      signals_only: signals_only,
      market_cache_path: market_path,
      moex_index_cache_path: moex_path,
      clock: -> { clock_time },
      sleeper: ->(_) {}
    )
    [runner, store, signal_log, cfg, ->(t) { clock_time = t }, market_path, moex_path]
  end

  it 'scans only sensitive without sending messages, opening positions or managing virtual trades' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: 102r, time: now })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: now, spike_close: 102, spike_vol: 80))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true })
      expect(md).to receive(:order_book).once.and_return(make_book(figi: 'FIGI_AAA', bid: 101.95, ask: 102, ts: now))
      cfg = TradingLogic::Rocket::Config.new('ROCKET_TELEGRAM' => '1', 'TELEGRAM_BOT_TOKEN' => 'test', 'TELEGRAM_CHAT_ID' => '1')
      runner, store, log = build_env(dir, now: now, market_data: md, config: cfg, notifier: double('notifier'), signals_only: true)
      expect(runner).not_to receive(:accompany_open_positions!)
      expect(runner).not_to receive(:execute_submissions!)
      expect(runner.run[:events].map { |e| e[:type] }).to eq([:signal_recorded])
      expect(runner.run[:status]).to eq(:duplicate_minute)
      expect(File.readlines(log.path).map { |row| JSON.parse(row) }).to contain_exactly(
        include('mode' => 'market_signal', 'variant' => 'sensitive', 'eligible_for_attempt' => true, 'skip_reason' => nil)
      )
      expect(store.load['variants'].values).to all(include('open_positions' => [], 'attempts' => [], 'reserved_orders' => []))
    end
  end

  it 'executes isolated virtual trades across variants, logs signals separately, and never sends real orders' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10) # Monday 12:00 MSK
      # Strict broker double without any order/account APIs — proves no real order can ever be called
      grpc_md = double('grpc_market_data')
      grpc_ins = double('grpc_instruments')
      strict_client = double('strict_broker_client', grpc_market_data: grpc_md, grpc_instruments: grpc_ins)

      # +1.2% growth, x4.2 volume -> triggers sensitive (0.75%/x3) and main (1%/x4), NOT strict (1.5%/x5)
      raw_candles = spike_candles(now: now, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 42).map do |c|
        OpenStruct.new(
          time: c.time,
          open: OpenStruct.new(units: c.open.to_i, nano: ((c.open - c.open.to_i) * 1_000_000_000).to_i),
          high: OpenStruct.new(units: c.high.to_i, nano: ((c.high - c.high.to_i) * 1_000_000_000).to_i),
          low: OpenStruct.new(units: c.low.to_i, nano: ((c.low - c.low.to_i) * 1_000_000_000).to_i),
          close: OpenStruct.new(units: c.close.to_i, nano: ((c.close - c.close.to_i) * 1_000_000_000).to_i),
          volume: c.volume, is_complete: true
        )
      end

      allow(grpc_md).to receive(:last_prices).and_return(
        OpenStruct.new(last_prices: [OpenStruct.new(figi: 'FIGI_AAA', price: OpenStruct.new(units: 101, nano: 200_000_000), time: now)])
      )
      allow(grpc_md).to receive(:candles).and_return(OpenStruct.new(candles: raw_candles))
      allow(grpc_ins).to receive(:share_by_ticker).and_return(
        OpenStruct.new(instrument: OpenStruct.new(
          ticker: 'AAA', figi: 'FIGI_AAA', uid: 'u1', lot: 1, currency: 'rub', class_code: 'TQBR',
          exchange: 'MOEX', min_price_increment: OpenStruct.new(units: 0, nano: 10_000_000),
          api_trade_available_flag: true, buy_available_flag: true, sell_available_flag: true,
          trading_status: 'SECURITY_TRADING_STATUS_NORMAL_TRADING'
        ))
      )
      allow(strict_client).to receive(:order_book).and_return(
        OpenStruct.new(
          success?: true,
          payload: {
            'figi' => 'FIGI_AAA',
            'bids' => [{ 'price' => { 'units' => '101', 'nano' => 150_000_000 }, 'quantity' => '20' }],
            'asks' => [{ 'price' => { 'units' => '101', 'nano' => 250_000_000 }, 'quantity' => '20' }],
            'limitUp' => { 'units' => '120', 'nano' => 0 },
            'orderbookTs' => now.iso8601
          }
        )
      )
      md = TradingLogic::Rocket::MarketData.new(strict_client)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })

      prev_auto = ENV.fetch('AUTO_CONFIRM', nil)
      ENV['AUTO_CONFIRM'] = '1'
      begin
        runner, store, signal_log, cfg, = build_env(dir, now: now, market_data: md)
        result = runner.run
        expect(result[:status]).to eq(:ok)

        state = store.load
        expect(state['variants']['main']['open_positions'].size).to eq(1)
        expect(state['variants']['sensitive']['open_positions'].size).to eq(1)
        expect(state['variants']['strict']['open_positions']).to be_empty
        expect(state['variants']['strict']['attempts_by_day']).to be_empty

        # Main target is +1%, sensitive target is +0.8% -> different sell limits!
        main_pos = state['variants']['main']['open_positions'].first
        sens_pos = state['variants']['sensitive']['open_positions'].first
        expect(TradingLogic::Rocket::Money.to_r(main_pos['sell_limit_price']))
          .to be > TradingLogic::Rocket::Money.to_r(sens_pos['sell_limit_price'])

        # Separate signal log recorded 2 entries (main + sensitive)
        logged = File.readlines(signal_log.path).map { |line| JSON.parse(line) }
        expect(logged.map { |r| r['variant'] }).to contain_exactly('main', 'sensitive')

        report_text = TradingLogic::Rocket::Report.format(
          TradingLogic::Rocket::Report.build(state: state, config: cfg, now: now, quotes: result[:quotes], events: result[:events])
        )
        expect(report_text).to include('ВИРТУАЛЬНО / СИМУЛЯЦИЯ')
        expect(report_text).to include('Зависшая сумма:')
        expect(report_text).to include('Нереализованный результат')
      ensure
        ENV['AUTO_CONFIRM'] = prev_auto
      end
    end
  end

  it 'consumes the daily attempt on an unfilled virtual buy order and blocks further buys that day' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(1012, 10), time: now })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: now, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })

      # Initial book is good at 101.25; confirmation book ran away to 102.00 -> unfilled!
      initial_book = make_book(figi: 'FIGI_AAA', bid: 101.20, ask: 101.25, ts: now)
      escaped_book = make_book(figi: 'FIGI_AAA', bid: 101.90, ask: 102.00, ts: now)
      allow(md).to receive(:order_book).and_return(initial_book, escaped_book, initial_book)

      runner, store, signal_log, _cfg, set_clock = build_env(dir, now: now, market_data: md)
      res1 = runner.run
      expect(res1[:events].count { |e| e[:type] == :buy_unfilled }).to eq(2) # main & sensitive

      state = store.load
      expect(state['variants']['main']['open_positions']).to be_empty
      expect(state['variants']['main']['reserved_orders']).to be_empty
      expect(state['variants']['main']['attempts_by_day']['2026-08-17']['status']).to eq('unfilled')
      expect(state['variants']['main']['stats']['unfilled_count']).to eq(1)

      # 15 minutes later on the SAME day -> signal recorded, but NO new attempt!
      later = now + (15 * 60)
      set_clock.call(later)
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: later, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:order_book).and_return(make_book(figi: 'FIGI_AAA', bid: 101.20, ask: 101.25, ts: later))
      res2 = runner.run
      expect(res2[:events].none? { |e| %i[buy_filled buy_unfilled].include?(e[:type]) }).to be(true)

      logged = File.readlines(signal_log.path).map { |line| JSON.parse(line) }
      expect(logged.last['skip_reason']).to eq('daily_attempt_used')
    end
  end

  it 'does not consume daily attempt on observation-only rejection (wide spread) and deduplicates same-minute runs' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(1012, 10), time: now })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: now, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).and_return(make_book(figi: 'FIGI_AAA', bid: 100.0, ask: 101.25, ts: now)) # spread > 1%

      runner, store, = build_env(dir, now: now, market_data: md)
      res1 = runner.run
      expect(res1[:status]).to eq(:ok)
      expect(store.load['variants']['main']['attempts_by_day']).to be_empty

      # Re-run in the exact same minute -> duplicate skipped with zero market calls
      expect(md).not_to receive(:last_prices)
      res_dup = runner.run
      expect(res_dup[:status]).to eq(:duplicate_minute)
    end
  end

  it 'enforces daily rollover on weekdays, no re-entry after sale same day, no averaging, and between-runs exit even with stale cache' do
    Dir.mktmpdir do |dir|
      # Day 1: Monday 2026-08-17 12:00 MSK (09:00 UTC)
      t1 = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return(
        'FIGI_AAA' => { price: Rational(450), time: t1 },
        'FIGI_BBB' => { price: Rational(450), time: t1 }
      )
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_AAA'))
                                       .and_return(spike_candles(now: t1, base_price: 440, spike_close: 450, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BBB')).and_return([])
      allow(md).to receive(:instrument_info).with(ticker: 'AAA').and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:instrument_info).with(ticker: 'BBB').and_return(make_info(ticker: 'BBB', figi: 'FIGI_BBB'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).with(figi: 'FIGI_AAA', depth: 10).and_return(make_book(figi: 'FIGI_AAA', bid: 449.9, ask: 450.0, ts: t1))

      runner, store, _log, _cfg, set_clock, market_path, moex_path = build_env(
        dir, now: t1, market_data: md, tickers: %w[AAA BBB], prices: { 'AAA' => 450.0, 'BBB' => 450.0 }
      )
      res1 = runner.run
      expect(res1[:events].count { |e| e[:type] == :buy_filled }).to eq(3) # +2.27% / x6 hits all 3 variants

      # Same week, 5 minutes later: AAA spikes through main & sensitive targets -> closes them between runs
      # AND BBB fires a signal -> still NO new buy in Week 1 after sale!
      t2 = t1 + (5 * 60)
      set_clock.call(t2)
      allow(md).to receive(:last_prices).and_return(
        'FIGI_AAA' => { price: Rational(452), time: t2 },
        'FIGI_BBB' => { price: Rational(450), time: t2 }
      )
      exit_candles = [
        make_candle(time: Time.utc(2026, 8, 17, 9, 2), close: 453, high: 455.0, volume: 40) # > 454.50 (main) and > 453.60 (sens), < 456.75 (strict)
      ]
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_AAA')).and_return(exit_candles)
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BBB'))
                                       .and_return(spike_candles(now: t2, base_price: 440, spike_close: 450, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:order_book).with(figi: 'FIGI_BBB', depth: 10).and_return(make_book(figi: 'FIGI_BBB', bid: 449.9, ask: 450.0, ts: t2))
      allow(md).to receive(:order_book).with(figi: 'FIGI_AAA', depth: 10).and_return(make_book(figi: 'FIGI_AAA', bid: 452.0, ask: 452.1, ts: t2))

      res2 = runner.run
      closed_variants = res2[:events].select { |e| e[:type] == :exit_filled }.map { |e| e[:variant] }
      expect(closed_variants).to contain_exactly('main', 'sensitive')
      # Strict still holds AAA (not yet at +1.5%), main & sensitive closed AAA and did NOT re-enter BBB on the SAME day
      state2 = store.load
      expect(state2['variants']['main']['open_positions']).to be_empty
      expect(state2['variants']['main']['closed_positions'].size).to eq(1)
      expect(state2['variants']['strict']['open_positions'].size).to eq(1)

      # Day 2: Tuesday 2026-08-18 12:00 MSK (09:00 UTC) -> next weekday allows a new attempt!
      t3 = Time.utc(2026, 8, 18, 9, 0, 10)
      set_clock.call(t3)
      write_fresh_caches(dir, now: t3, tickers: %w[AAA BBB], prices: { 'AAA' => 450.0, 'BBB' => 450.0 })
      allow(md).to receive(:last_prices).and_return(
        'FIGI_AAA' => { price: Rational(450), time: t3 },
        'FIGI_BBB' => { price: Rational(450), time: t3 }
      )
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_AAA'))
                                       .and_return(spike_candles(now: t3, base_price: 440, spike_close: 450, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BBB')).and_return([])
      allow(md).to receive(:order_book).with(figi: 'FIGI_AAA', depth: 10).and_return(make_book(figi: 'FIGI_AAA', bid: 449.9, ask: 450.0, ts: t3))

      runner.run
      state3 = store.load
      # main & sensitive opened AAA again on Day 2; strict STILL holds AAA from Day 1 -> averaging BLOCKED!
      expect(state3['variants']['main']['open_positions'].size).to eq(1)
      expect(state3['variants']['strict']['open_positions'].size).to eq(1)
      expect(state3['variants']['strict']['attempts_by_day'].keys).to eq(['2026-08-17'])

      # Now strict gets a signal on BBB on Day 2 while holding AAA -> ALLOWED (new position while stuck exists!)
      t4 = t3 + 120
      set_clock.call(t4)
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_AAA')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BBB'))
                                       .and_return(spike_candles(now: t4, base_price: 440, spike_close: 450, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:order_book).with(figi: 'FIGI_BBB', depth: 10).and_return(make_book(figi: 'FIGI_BBB', bid: 449.9, ask: 450.0, ts: t4))

      runner.run
      expect(store.load['variants']['strict']['open_positions'].map { |p| p['ticker'] }).to contain_exactly('AAA', 'BBB')

      # Stale caches: entry scan is skipped, yet old strict AAA position is STILL accompanied and exited!
      stale_ts = (t4 - (100 * 3600)).iso8601
      File.write(market_path, JSON.generate('updated_at' => stale_ts, 'instruments' => []))
      File.write(moex_path, JSON.generate('updated_at' => stale_ts, 'index' => 'IMOEX', 'instruments' => []))

      t5 = t4 + 300
      set_clock.call(t5)
      allow(md).to receive(:last_prices).and_return(
        'FIGI_AAA' => { price: Rational(460), time: t5 },
        'FIGI_BBB' => { price: Rational(445), time: t5 }
      )
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_AAA'))
                                       .and_return([make_candle(time: Time.utc(2026, 8, 18, 9, 4), close: 460, high: 460.0, volume: 30)])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BBB')).and_return([])
      allow(md).to receive(:order_book).with(figi: 'FIGI_AAA', depth: 10).and_return(make_book(figi: 'FIGI_AAA', bid: 459.9, ask: 460.0, ts: t5))

      res5 = runner.run
      expect(res5[:universe][:ok]).to be(false)
      expect(res5[:events].any? { |e| e[:type] == :exit_filled && e[:variant] == 'strict' && e[:ticker] == 'AAA' }).to be(true)
      expect(res5[:events].any? { |e| e[:type] == :exit_filled && e[:variant] == 'main' && e[:ticker] == 'AAA' }).to be(true)
    end
  end

  it 'enforces the 2000 RUB open+reserved ceiling independently per variant without wasting weekly attempts' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return(
        'FIGI_BIG' => { price: Rational(400), time: now },
        'FIGI_SMALL' => { price: Rational(150), time: now }
      )
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BIG'))
                                       .and_return(spike_candles(now: now, base_price: 390, spike_close: 400, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_SMALL')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_H0')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_H1')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_H2')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_H3')).and_return([])
      allow(md).to receive(:instrument_info).with(ticker: 'BIG').and_return(make_info(ticker: 'BIG', figi: 'FIGI_BIG'))
      allow(md).to receive(:instrument_info).with(ticker: 'SMALL').and_return(make_info(ticker: 'SMALL', figi: 'FIGI_SMALL'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).with(figi: 'FIGI_BIG', depth: 10).and_return(make_book(figi: 'FIGI_BIG', bid: 399.9, ask: 400.0, ts: now))
      allow(md).to receive(:order_book).with(figi: 'FIGI_SMALL', depth: 10)
                                       .and_return(make_book(figi: 'FIGI_SMALL', bid: 149.9, ask: 150.0, ts: now + 120))

      runner, store, _log, _cfg, set_clock = build_env(
        dir, now: now, market_data: md, tickers: %w[BIG SMALL], prices: { 'BIG' => 400.0, 'SMALL' => 150.0 }
      )

      # Preload main with 4 stuck positions = 1800 RUB (200 RUB left under 2000 ceiling); strict has 0 RUB
      state = store.default_state
      4.times do |i|
        state['variants']['main']['open_positions'] << {
          'position_id' => "h#{i}", 'ticker' => "HOLD#{i}", 'figi' => "FIGI_H#{i}",
          'lots' => 1, 'shares' => 1, 'buy_total_cost' => '450', 'sell_limit_price' => '500',
          'opened_at' => (now - 86_400).iso8601, 'last_exit_checked_at' => now.iso8601
        }
      end
      store.save(state)

      runner.run
      after_big = store.load
      # main: 400 RUB lot exceeds remaining 200 RUB -> blocked, daily attempt NOT spent
      expect(after_big['variants']['main']['attempts_by_day']).to be_empty
      # strict & sensitive: had room -> bought BIG
      expect(after_big['variants']['strict']['open_positions'].map { |p| p['ticker'] }).to eq(['BIG'])

      # 2 minutes later: SMALL (150 RUB + 0.45 fee = 150.45 <= 200 RUB) fits main's remaining ceiling!
      t2 = now + 120
      set_clock.call(t2)
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_BIG')).and_return([])
      allow(md).to receive(:candles_1m).with(hash_including(figi: 'FIGI_SMALL'))
                                       .and_return(spike_candles(now: t2, base_price: 145, spike_close: 150, base_vol: 10, spike_vol: 60))
      runner.run
      expect(store.load['variants']['main']['open_positions'].map { |p| p['ticker'] }).to include('SMALL')
    end
  end

  it 'recovers interrupted reservations, skips on busy lock, and fails closed on corrupted state' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return({})
      allow(md).to receive(:candles_1m).and_return([])

      runner, store, = build_env(dir, now: now, market_data: md)

      # Seed an interrupted reservation from a crashed previous run
      state = store.default_state
      entry = {
        'attempt_id' => 'a-crashed', 'day_key' => '2026-08-17', 'ticker' => 'AAA', 'figi' => 'FIGI_AAA',
        'reserved_cost' => '300', 'status' => 'submitted', 'submitted_at' => (now - 120).iso8601
      }
      state['variants']['main']['attempts_by_day']['2026-08-17'] = entry.dup
      state['variants']['main']['reserved_orders'] << entry
      store.save(state)

      res = runner.run
      expect(res[:events].any? { |e| e[:type] == :attempt_recovered_unfilled && e[:variant] == 'main' }).to be(true)
      reloaded = store.load
      expect(reloaded['variants']['main']['reserved_orders']).to be_empty
      expect(reloaded['variants']['main']['attempts_by_day']['2026-08-17']['status']).to eq('unfilled')

      # Busy lock -> skipped cleanly
      File.open(store.lock_path, File::RDWR | File::CREAT, 0o600) do |held|
        held.flock(File::LOCK_EX | File::LOCK_NB)
        expect(runner.run[:status]).to eq(:locked)
      end

      # Corrupted state -> raises CorruptedStateError without overwriting file
      File.write(store.state_path, '{corrupt')
      expect { runner.run }.to raise_error(TradingLogic::Rocket::StateStore::CorruptedStateError)
      expect(File.read(store.state_path)).to eq('{corrupt')
    end
  end

  it 'keeps Telegram notifications strictly opt-in and labels messages as virtual simulation' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(1012, 10), time: now })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: now, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).and_return(make_book(figi: 'FIGI_AAA', bid: 101.15, ask: 101.25, ts: now))

      notifier = instance_double(TradingLogic::Rocket::Notifier)
      expect(notifier).not_to receive(:notify)

      cfg_off = TradingLogic::Rocket::Config.new(
        'ROCKET_FILL_DELAY_SEC' => '0', 'TELEGRAM_BOT_TOKEN' => 'tok', 'TELEGRAM_CHAT_ID' => '1'
      )
      runner_off, = build_env(dir, now: now, market_data: md, config: cfg_off, notifier: notifier)
      runner_off.run

      cfg_on = TradingLogic::Rocket::Config.new(
        'ROCKET_FILL_DELAY_SEC' => '0', 'ROCKET_TELEGRAM' => '1',
        'ROCKET_TELEGRAM_BOT_TOKEN' => 'tok', 'ROCKET_TELEGRAM_CHAT_ID' => '1'
      )
      real_notifier = TradingLogic::Rocket::Notifier.new(config: cfg_on)
      expect(real_notifier).to receive(:send_telegram) do |args|
        expect(args[:text]).to include('ВИРТУАЛЬНО')
        true
      end
      Dir.mktmpdir do |dir2|
        runner_on, = build_env(dir2, now: now, market_data: md, config: cfg_on, notifier: real_notifier)
        runner_on.run
      end
    end
  end

  it 'does not lose a profitable exit when candle API temporarily fails and recovers on a later run' do
    Dir.mktmpdir do |dir|
      t0 = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(100), time: t0 })

      runner, store, _log, _cfg, set_clock = build_env(dir, now: t0, market_data: md, tickers: ['AAA'])
      state = store.default_state
      state['variants']['main']['open_positions'] << {
        'position_id' => 'p-recover', 'ticker' => 'AAA', 'figi' => 'FIGI_AAA',
        'lots' => 1, 'shares' => 1, 'buy_total_cost' => '100.3', 'sell_limit_price' => '101',
        'opened_at' => t0.iso8601, 'last_exit_checked_at' => t0.iso8601
      }
      store.save(state)

      # Run 1 at 09:03:10: candles API fails -> last_exit_checked_at MUST NOT advance!
      t1 = t0 + (3 * 60)
      set_clock.call(t1)
      allow(md).to receive(:candles_1m_result).and_return({ ok: false, candles: [], safe_checked_until: nil })
      allow(md).to receive(:candles_1m).and_return([])
      res1 = runner.run
      expect(res1[:events]).to be_empty
      expect(store.load['variants']['main']['open_positions'].first['last_exit_checked_at']).to eq(t0.iso8601)

      # Run 2 at 09:05:10: API recovers, requests starting from t0 - 60 and catches the 09:01 spike!
      t2 = t0 + (5 * 60)
      set_clock.call(t2)
      expect(md).to receive(:candles_1m_result).with(figi: 'FIGI_AAA', from: t0 - 60, to: t2).and_return(
        {
          ok: true,
          candles: [make_candle(time: Time.utc(2026, 8, 17, 9, 1), close: 100.8, high: 101.5, volume: 40)],
          safe_checked_until: t2
        }
      )
      res2 = runner.run
      expect(res2[:events].any? { |e| e[:type] == :exit_filled && e[:variant] == 'main' && e[:ticker] == 'AAA' }).to be(true)
      expect(store.load['variants']['main']['open_positions']).to be_empty
    end
  end

  it 'blocks falling-rocket entries on pullback and marks buy unfilled if confirm book is older than submission' do
    Dir.mktmpdir do |dir|
      t1 = Time.utc(2026, 8, 17, 9, 0, 10)
      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(1001, 10), time: t1 })
      # Signal candle closed at 110 (+10%), but current ask crashed to 100.10 (-9% pullback)
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: t1, base_price: 100, spike_close: 110, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).and_return(make_book(figi: 'FIGI_AAA', bid: 100.0, ask: 100.10, ts: t1))

      runner, store, signal_log, _cfg, set_clock = build_env(dir, now: t1, market_data: md, tickers: ['AAA'])
      runner.run
      expect(store.load['variants']['main']['attempts_by_day']).to be_empty
      logged = File.readlines(signal_log.path).map { |l| JSON.parse(l) }
      expect(logged.last['skip_reason']).to eq('pullback_too_deep')

      # Next minute: valid initial book at 110.10, but confirm book has timestamp OLDER than submission -> unfilled!
      t2 = t1 + 60
      set_clock.call(t2)
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(110), time: t2 })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: t2, base_price: 100, spike_close: 110, base_vol: 10, spike_vol: 60))
      initial_book = make_book(figi: 'FIGI_AAA', bid: 110.0, ask: 110.10, ts: t2 - 1)
      stale_confirm = make_book(figi: 'FIGI_AAA', bid: 110.0, ask: 110.10, ts: t2 - 1) # older than submission at t2!
      allow(md).to receive(:order_book).and_return(initial_book, stale_confirm)

      res2 = runner.run
      unfilled = res2[:events].select { |e| e[:type] == :buy_unfilled }
      expect(unfilled.size).to eq(3)
      expect(unfilled.first[:reason]).to eq('confirm_book_older_than_submission')
      expect(store.load['variants']['main']['open_positions']).to be_empty
      expect(store.load['variants']['main']['attempts_by_day']['2026-08-17']['status']).to eq('unfilled')
    end
  end

  it 'filters out unaffordable lots before cold-start candidate selection and formats compact no-op summary' do
    Dir.mktmpdir do |dir|
      now = Time.utc(2026, 8, 17, 9, 0, 10)
      expensive_tickers = (1..16).map { |i| "EXP#{i}" }
      all_tickers = expensive_tickers + ['CHEAP']
      prices = expensive_tickers.to_h { |t| [t, 1500.0] }.merge('CHEAP' => 101.2)
      quotes = expensive_tickers.to_h { |t| ["FIGI_#{t}", { price: Rational(1500), time: now }] }
                                .merge('FIGI_CHEAP' => { price: Rational(1012, 10), time: now })

      md = double('market_data')
      allow(md).to receive(:last_prices).and_return(quotes)
      # Must NOT waste candle calls on any of the 16 expensive tickers!
      expect(md).to receive(:candles_1m).once.with(hash_including(figi: 'FIGI_CHEAP')).and_return(
        spike_candles(now: now, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60)
      )
      allow(md).to receive(:instrument_info).with(ticker: 'CHEAP').and_return(make_info(ticker: 'CHEAP', figi: 'FIGI_CHEAP'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })
      allow(md).to receive(:order_book).with(figi: 'FIGI_CHEAP', depth: 10)
                                       .and_return(make_book(figi: 'FIGI_CHEAP', bid: 101.15, ask: 101.25, ts: now))

      runner, store, _log, cfg, = build_env(dir, now: now, market_data: md, tickers: all_tickers, prices: prices)
      res = runner.run
      expect(store.load['variants']['main']['open_positions'].map { |p| p['ticker'] }).to eq(['CHEAP'])

      summary = TradingLogic::Rocket::Report.compact_summary(res, config: cfg)
      expect(summary).to include('[ВИРТУАЛЬНО]')
      expect(summary).to include('открыто=main:1/sensitive:1/strict:0')
    end
  end

  it 'records fill time after confirm book fetch using orderbook_ts across minute boundaries so entry minute never triggers exit' do
    Dir.mktmpdir do |dir|
      t_submit = Time.utc(2026, 8, 17, 9, 0, 59.900)
      book_ts_next_min = Time.utc(2026, 8, 17, 9, 1, 0.199)

      md = double('market_data')
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(1012, 10), time: t_submit })
      allow(md).to receive(:candles_1m).and_return(spike_candles(now: t_submit, base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol: 60))
      allow(md).to receive(:instrument_info).and_return(make_info(ticker: 'AAA', figi: 'FIGI_AAA'))
      allow(md).to receive(:tradable_instrument?).and_return(true)
      allow(md).to receive(:session_open?).and_return({ open: true, reason: 'open', exchange: 'MOEX' })

      initial_book = make_book(figi: 'FIGI_AAA', bid: 101.15, ask: 101.25, ts: t_submit)
      confirm_book = make_book(figi: 'FIGI_AAA', bid: 101.15, ask: 101.25, ts: book_ts_next_min)
      allow(md).to receive(:order_book).and_return(initial_book, confirm_book)

      runner, store, _log, _cfg, set_clock = build_env(dir, now: t_submit, market_data: md, tickers: ['AAA'])
      runner.run

      pos = store.load['variants']['main']['open_positions'].first
      expect(pos['opened_at']).to eq('2026-08-17T09:01:00.199Z')

      # Next run at 09:02:10: candle 09:01 (where fill actually happened at 09:01:00.199) has high=120 -> MUST NOT exit!
      t_check = Time.utc(2026, 8, 17, 9, 2, 10)
      set_clock.call(t_check)
      allow(md).to receive(:last_prices).and_return('FIGI_AAA' => { price: Rational(101), time: t_check })
      allow(md).to receive(:candles_1m_result).and_return(
        {
          ok: true,
          candles: [make_candle(time: Time.utc(2026, 8, 17, 9, 1), close: 101, high: 120, volume: 50)],
          safe_checked_until: t_check
        }
      )
      allow(md).to receive(:candles_1m).and_return([])
      res_check = runner.run
      expect(res_check[:events].none? { |e| e[:type] == :exit_filled }).to be(true)
      expect(store.load['variants']['main']['open_positions'].size).to eq(1)
    end
  end

  it 'does not run or query market data on Saturdays and Sundays (Moscow time)' do
    Dir.mktmpdir do |dir|
      saturday_msk = Time.utc(2026, 8, 15, 9, 0, 10) # 12:00 MSK Saturday
      sunday_msk = Time.utc(2026, 8, 16, 9, 0, 10)   # 12:00 MSK Sunday
      md = double('market_data')
      expect(md).not_to receive(:last_prices)
      expect(md).not_to receive(:candles_1m)
      expect(md).not_to receive(:order_book)

      runner, _store, _log, _cfg, set_clock = build_env(dir, now: saturday_msk, market_data: md, tickers: ['AAA'])
      expect(runner.run).to include(status: :weekend, skipped: true)

      set_clock.call(sunday_msk)
      expect(runner.run).to include(status: :weekend, skipped: true)
    end
  end
end
