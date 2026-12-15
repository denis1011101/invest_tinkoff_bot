# frozen_string_literal: true

require 'spec_helper'
require_relative '../../lib/rocket'

RSpec.describe TradingLogic::Rocket::Model do
  let(:config) { TradingLogic::Rocket::Config.new }
  let(:main_variant) { config.variants.find { |v| v.key == 'main' } }
  let(:now) { Time.utc(2026, 8, 17, 9, 0, 10) } # 12:00:10 MSK

  def make_candle(time:, close:, volume:, high: nil, low: nil, open: nil, complete: true)
    TradingLogic::Rocket::Candle.new(
      time: time,
      open: TradingLogic::Rocket::Money.to_r(open || close),
      high: TradingLogic::Rocket::Money.to_r(high || close),
      low: TradingLogic::Rocket::Money.to_r(low || close),
      close: TradingLogic::Rocket::Money.to_r(close),
      volume: volume,
      complete: complete
    )
  end

  def make_book(bid:, ask:, bid_qty: 20, ask_qty: 20, limit_up: 150, ts: now)
    TradingLogic::Rocket::OrderBook.new(
      figi: 'FIGI1',
      bids: bid ? [TradingLogic::Rocket::BookLevel.new(price: TradingLogic::Rocket::Money.to_r(bid), quantity: bid_qty)] : [],
      asks: ask ? [TradingLogic::Rocket::BookLevel.new(price: TradingLogic::Rocket::Money.to_r(ask), quantity: ask_qty)] : [],
      limit_up: limit_up ? TradingLogic::Rocket::Money.to_r(limit_up) : nil,
      orderbook_ts: ts
    )
  end

  def build_baseline_and_spike(base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol_per_min: 50)
    candles = []
    # Baseline: 60 minutes from 07:57 to 08:56 UTC
    60.times do |i|
      t = Time.utc(2026, 8, 17, 7, 57) + (i * 60)
      candles << make_candle(time: t, close: base_price, volume: base_vol)
    end
    # Signal 3-min window: 08:57, 08:58, 08:59 (completed by 09:00:00 <= 09:00:10)
    candles << make_candle(time: Time.utc(2026, 8, 17, 8, 57), close: base_price + 0.4, volume: spike_vol_per_min)
    candles << make_candle(time: Time.utc(2026, 8, 17, 8, 58), close: base_price + 0.8, volume: spike_vol_per_min)
    candles << make_candle(time: Time.utc(2026, 8, 17, 8, 59), close: spike_close, volume: spike_vol_per_min)
    candles
  end

  describe '.evaluate_signal' do
    it 'computes 3-min growth and volume multiple strictly from completed candles without lookahead' do
      candles = build_baseline_and_spike(base_price: 100, spike_close: 101.2, base_vol: 10, spike_vol_per_min: 50)
      # Add an incomplete current candle and a future candle with huge spike: both MUST be ignored
      candles << make_candle(time: Time.utc(2026, 8, 17, 9, 0), close: 120, volume: 9999, complete: false)
      candles << make_candle(time: Time.utc(2026, 8, 17, 9, 1), close: 130, volume: 9999, complete: true)

      res = described_class.evaluate_signal(candles: candles, now: now, config: config)
      expect(res[:ok]).to be(true)
      expect(res[:growth]).to eq(Rational(12, 1000)) # +1.2%
      expect(res[:volume_multiple]).to eq(Rational(5)) # 150 / 30 = x5
      expect(res[:candle_time]).to eq(Time.utc(2026, 8, 17, 8, 59))
    end

    it 'skips on stale candles, insufficient baseline or session boundary crossing' do
      stale_candles = build_baseline_and_spike
      res = described_class.evaluate_signal(candles: stale_candles, now: now + 600, config: config)
      expect(res[:ok]).to be(false)
      expect(res[:reason]).to eq('stale_candles')

      # Too early in main session (only 10 minutes after 07:00 UTC open)
      early_now = Time.utc(2026, 8, 17, 7, 10, 5)
      early_candles = (0..9).map { |m| make_candle(time: Time.utc(2026, 8, 17, 7, m), close: 100 + m, volume: 100) }
      early_res = described_class.evaluate_signal(candles: early_candles, now: early_now, config: config)
      expect(early_res[:ok]).to be(false)
      expect(early_res[:reason]).to eq('insufficient_baseline_slots')
    end
  end

  describe '.validate_order_book' do
    it 'validates spread, chase, pullback, freshness (fail-closed on nil ts) and limit_up' do
      ok_book = make_book(bid: 101.0, ask: 101.1, ts: now - 2)
      expect(described_class.validate_order_book(book: ok_book, signal_close: Rational(101), now: now, config: config)[:ok]).to be(true)

      wide_book = make_book(bid: 100.0, ask: 101.0, ts: now - 2)
      expect(described_class.validate_order_book(book: wide_book, signal_close: Rational(100), now: now, config: config)[:reason])
        .to eq('spread_too_wide')

      chased_book = make_book(bid: 102.0, ask: 102.1, ts: now - 2)
      expect(described_class.validate_order_book(book: chased_book, signal_close: Rational(101), now: now, config: config)[:reason])
        .to eq('chase_too_high')

      # Falling rocket: signal_close = 110, current ask = 100.10 (-9%) -> rejected!
      falling_book = make_book(bid: 100.0, ask: 100.10, ts: now - 2)
      expect(described_class.validate_order_book(book: falling_book, signal_close: Rational(110), now: now, config: config)[:reason])
        .to eq('pullback_too_deep')

      # Small pullback within 0.5% -> allowed
      small_pullback = make_book(bid: 109.5, ask: 109.6, ts: now - 2)
      expect(described_class.validate_order_book(book: small_pullback, signal_close: Rational(110), now: now, config: config)[:ok])
        .to be(true)

      plank_book = make_book(bid: 109.9, ask: 110.0, limit_up: 110.0, ts: now - 2)
      expect(described_class.validate_order_book(book: plank_book, signal_close: Rational(110), now: now, config: config)[:reason])
        .to eq('at_limit_up')

      stale_book = make_book(bid: 101.0, ask: 101.1, ts: now - 60)
      expect(described_class.validate_order_book(book: stale_book, signal_close: Rational(101), now: now, config: config)[:reason])
        .to eq('stale_order_book')

      missing_ts_book = make_book(bid: 101.0, ask: 101.1, ts: nil)
      expect(described_class.validate_order_book(book: missing_ts_book, signal_close: Rational(101), now: now, config: config)[:reason])
        .to eq('missing_order_book_ts')
    end
  end

  describe '.simulate_buy_fill' do
    it 'rejects confirmation book with missing timestamp or timestamp older than virtual order submission' do
      submitted_at = now
      confirm_now = now + 2

      missing_ts_book = make_book(bid: 100.9, ask: 101.0, ts: nil)
      res_nil = described_class.simulate_buy_fill(
        book: missing_ts_book, limit_buy_price: Rational(101), requested_lots: 1, lot_size: 1,
        now: confirm_now, config: config, submitted_at: submitted_at
      )
      expect(res_nil[:status]).to eq('unfilled')
      expect(res_nil[:reason]).to eq('confirm_book_missing_ts')

      older_book = make_book(bid: 100.9, ask: 101.0, ts: submitted_at - 1)
      res_old = described_class.simulate_buy_fill(
        book: older_book, limit_buy_price: Rational(101), requested_lots: 1, lot_size: 1,
        now: confirm_now, config: config, submitted_at: submitted_at
      )
      expect(res_old[:status]).to eq('unfilled')
      expect(res_old[:reason]).to eq('confirm_book_older_than_submission')

      fresh_book = make_book(bid: 100.9, ask: 101.0, ts: submitted_at + 1)
      res_ok = described_class.simulate_buy_fill(
        book: fresh_book, limit_buy_price: Rational(101), requested_lots: 1, lot_size: 1,
        now: confirm_now, config: config, submitted_at: submitted_at
      )
      expect(res_ok[:status]).to eq('filled')
    end
  end

  describe '.plan_buy_order and .compute_sell_limit' do
    it 'enforces 500 RUB budget including buy commission and whole lots' do
      # 1 lot = 499 RUB -> fee 1.50 -> total 500.50 > 500 -> rejected
      book_too_expensive = make_book(bid: 498.8, ask: 499.0)
      res = described_class.plan_buy_order(
        book: book_too_expensive, lot_size: 1, tick: Rational(1, 100),
        variant: main_variant, remaining_ceiling: Rational(2000), config: config
      )
      expect(res[:ok]).to be(false)
      expect(res[:reason]).to eq('lot_exceeds_budget')

      # 1 lot = 160 RUB -> 3 lots = 480 + 1.44 = 481.44 <= 500
      book_ok = make_book(bid: 159.9, ask: 160.0)
      plan = described_class.plan_buy_order(
        book: book_ok, lot_size: 1, tick: Rational(1, 100),
        variant: main_variant, remaining_ceiling: Rational(2000), config: config
      )
      expect(plan[:ok]).to be(true)
      expect(plan[:lots]).to eq(3)
      expect(plan[:reserved_cost]).to eq(Rational(48_144, 100))
      expect(plan[:expected_sell_price]).to eq(Rational(16_160, 100))
      expect(plan[:expected_net_pnl]).to be > 0
    end

    it 'rejects entry when configured fees make nominal target non-positive after both commissions' do
      high_fee_cfg = TradingLogic::Rocket::Config.new('ROCKET_FEE_RATE' => '0.006') # 0.6% per side = 1.2% round trip
      book = make_book(bid: 99.9, ask: 100.0)
      plan = described_class.plan_buy_order(
        book: book, lot_size: 1, tick: Rational(1, 100),
        variant: main_variant, remaining_ceiling: Rational(2000), config: high_fee_cfg
      )
      expect(plan[:ok]).to be(false)
      expect(plan[:reason]).to eq('non_positive_net_target')
    end

    it 'always guarantees strictly positive net profit on compute_sell_limit with tick & kopeck rounding' do
      # Tiny 1 RUB lot where kopeck fee rounding eats +1% nominal gain -> bumped up by ticks
      sell_plan = described_class.compute_sell_limit(
        fill_price: Rational(1), lots: 1, lot_size: 1,
        buy_total_cost: Rational(101, 100), target: Rational(1, 100),
        tick: Rational(1, 100), fee_rate: Rational(3, 1000)
      )
      expect(sell_plan[:nominal_net_pnl]).to be <= 0
      expect(sell_plan[:adjusted_for_positive_net]).to be(true)
      expect(sell_plan[:expected_net_pnl]).to be > 0
      expect(TradingLogic::Rocket::Money.on_tick?(sell_plan[:sell_price], Rational(1, 100))).to be(true)
    end
  end

  describe '.check_exit' do
    let(:position) do
      {
        'position_id' => 'p1',
        'ticker' => 'AAA',
        'figi' => 'FIGI1',
        'lots' => 2,
        'shares' => 2,
        'buy_total_cost' => '200.6',
        'sell_limit_price' => '101',
        'opened_at' => '2026-08-17T09:00:12Z'
      }
    end

    it 'never triggers on candles at or before entry minute (no pre-entry highs)' do
      pre_and_entry_candles = [
        make_candle(time: Time.utc(2026, 8, 17, 8, 59), close: 100, high: 105, volume: 100),
        make_candle(time: Time.utc(2026, 8, 17, 9, 0), close: 100, high: 105, volume: 100)
      ]
      res = described_class.check_exit(
        position: position, candles: pre_and_entry_candles, live_book: nil,
        now: Time.utc(2026, 8, 17, 9, 2, 0), config: config
      )
      expect(res[:filled]).to be(false)
    end

    it 'respects through vs touch exit modes between runs and records model assumptions' do
      touch_candle = [make_candle(time: Time.utc(2026, 8, 17, 9, 1), close: 100.8, high: 101, volume: 50)]
      check_now = Time.utc(2026, 8, 17, 9, 3, 0)

      # Default mode is :through -> touching 101 does NOT fill
      through_res = described_class.check_exit(position: position, candles: touch_candle, live_book: nil, now: check_now, config: config)
      expect(through_res[:filled]).to be(false)

      # :touch mode fills at 101
      touch_cfg = TradingLogic::Rocket::Config.new('ROCKET_EXIT_FILL_MODE' => 'touch')
      touch_res = described_class.check_exit(position: position, candles: touch_candle, live_book: nil, now: check_now, config: touch_cfg)
      expect(touch_res[:filled]).to be(true)
      expect(touch_res[:exit_price]).to eq(Rational(101))
      expect(touch_res[:realized_net_pnl]).to be > 0
      expect(touch_res[:fill_source]).to eq('between_runs_candle_high_touch')
      expect(touch_res[:assumptions]).to include('limit_fill_at_order_price')
    end

    it 'does not advance checked_until when candles_ok is false' do
      res = described_class.check_exit(
        position: position, candles: [], live_book: nil,
        now: Time.utc(2026, 8, 17, 9, 5, 10), config: config,
        candles_ok: false, safe_checked_until: nil
      )
      expect(res[:filled]).to be(false)
      expect(res[:checked_until]).to be_nil
    end
  end
end
