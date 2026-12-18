# frozen_string_literal: true

require 'spec_helper'
require 'tmpdir'
require_relative '../lib/rocket_live/worker'
require_relative '../lib/rocket_live/broker'

RSpec.describe TradingLogic::RocketLive do
  let(:live) { described_class }
  let(:rocket) { TradingLogic::Rocket }
  let(:now) { Time.utc(2026, 12, 18, 12, 10, 15) }
  let(:path) { File.join(@dir, 'once.json') }
  let(:store) { live::State.new(path) }
  let(:client) { live::Broker.new(token: 'fake') }
  let(:market) { rocket::MarketData.new(client) }
  let(:worker) { live::Worker.new(store: store, broker: client, market: market, clock: -> { @time }) }
  let(:signal) do
    { 'recorded_at' => (now - 12).iso8601, 'candle_time' => (now - 75).iso8601, 'mode' => 'market_signal',
      'ticker' => 'TEST', 'figi' => 'F', 'variant' => 'sensitive', 'eligible_for_attempt' => true }
  end
  let(:info) do
    rocket::InstrumentInfo.new(ticker: 'TEST', figi: 'F', lot: 1, currency: 'rub', class_code: 'TQBR', exchange: 'MOEX',
                               min_price_increment: 0.05r, api_trade_available: true, buy_available: true,
                               sell_available: true, trading_status: 'NORMAL_TRADING')
  end
  let(:book) do
    rocket::OrderBook.new(figi: 'F', orderbook_ts: now, limit_down: 190r, limit_up: 300r,
                          bids: [rocket::BookLevel.new(price: 241.5r, quantity: 3)],
                          asks: [rocket::BookLevel.new(price: 241.55r, quantity: 3)])
  end
  let(:main) { TradingLogic::StrategyHelpers.ensure_state_defaults!({}) }
  let(:requests) { [] }
  let(:portfolio) { Struct.new(:positions, :total_amount_shares, :total_amount_portfolio).new([], 5000, 10_000) }
  let(:buy) { report('BUY', 'FILL', 2).merge('executedOrderPrice' => rub(241, 550_000_000)) }
  let(:sale) { report('SELL', 'NEW', 0) }

  def rub(units, nano = 0)
    { 'units' => units.to_s, 'nano' => nano, 'currency' => 'rub' }
  end

  def report(direction, status, done)
    { 'figi' => 'F', 'orderId' => "id-#{direction}", 'direction' => "ORDER_DIRECTION_#{direction}", 'orderType' => 'ORDER_TYPE_LIMIT',
      'executionReportStatus' => "EXECUTION_REPORT_STATUS_#{status}", 'lotsExecuted' => done.to_s, 'lotsRequested' => '2' }
  end

  def run_worker
    worker.run([signal])
  end

  around do |example|
    old = ENV.to_h
    ENV.update('AUTO_CONFIRM' => '1', 'SHADOW_BUYS' => '0', 'MAX_DAILY_BUY_RUB' => '1800',
               'MAX_SHARES_SHARE' => '0.9', 'MAX_POSITION_SHARE' => '0.33', 'MAX_LOT_COUNT' => '0', 'MAX_LOT_RUB' => '900')
    Dir.mktmpdir do |dir|
      @dir = dir
      example.run
    end
  ensure
    ENV.replace(old)
    live::Guard.load!(live::State.new(path))
  end

  before do
    @time = now
    store.arm!('account', now - 60)
    stub_const('TradingLogic::RocketLive::Entry::MAIN_STATE', File.join(@dir, 'main.json'))
    File.write(live::Entry::MAIN_STATE, JSON.generate(main))
    allow(client).to receive(:account).and_return('account')
    allow(client).to receive(:cash_lots).and_return(2)
    allow(client).to receive(:clear_orders?).and_return(true)
    allow(client).to receive(:available_shares).and_return(0, 2)
    allow(client).to receive(:estimate).and_return([483.10r, 1.45r, 484.55r])
    allow(TradingLogic::StrategyHelpers).to receive(:load_portfolio_snapshot).and_return(portfolio)
    allow(TradingLogic::StrategyHelpers).to receive(:load_positions_snapshot).and_return({ money: [rub(600)] })
    allow(rocket::Universe).to receive(:load).and_return({ instruments: [{ ticker: 'TEST', figi: 'F', lot: 1 }] })
    allow(market).to receive(:instrument_info).and_return(info)
    allow(market).to receive(:session_open?).and_return({ open: true })
    allow(market).to receive(:order_book).and_return(book)
    candles = (1..40).map do |k|
      rocket::Candle.new(time: now - 15 - (60 * k), close: k <= 3 ? 241.5r : 239r, volume: k <= 3 ? 500 : 100, complete: true)
    end
    allow(market).to receive(:candles_1m_result).and_return({ ok: true, candles: candles })
    allow(client).to receive(:order_request) do |route, params|
      raise 'Unexpected request' unless route == '/PostOrder'

      requests << params
      expect(store.read['request']).to eq(params[:orderId])
      InvestTinkoff::V2::Response.new(params[:direction] == 'ORDER_DIRECTION_BUY' ? buy : sale, 200)
    end
  end

  it 'reserves the ticker and daily budget, places exactly one capped buy and closes at a tick-rounded target' do
    run_worker
    expect(requests.size).to eq(2)
    expect(requests.first).to include(quantity: '2', timeInForce: 'TIME_IN_FORCE_FILL_OR_KILL', confirmMarginTrade: false,
                                      price: { units: '241', nano: 550_000_000 })
    expect(requests.last).to include(quantity: '2', timeInForce: 'TIME_IN_FORCE_DAY', direction: 'ORDER_DIRECTION_SELL',
                                     price: { units: '243', nano: 500_000_000 })
    live::Guard.load!(store)
    expect(live::Guard.reserved?('F')).to be(true)
    expect(live::Guard.reserved?('X')).to be(false)
    allow(TradingLogic::StrategyHelpers).to receive(:today_key).and_return('2026-12-18')
    expect(TradingLogic::StrategyHelpers.daily_buy_within_limit?(main, 1400)).to be(false)
    allow(client).to receive(:lookup).and_return(report('SELL', 'PARTIALLYFILL', 1), report('SELL', 'FILL', 2))
    3.times { run_worker }
    expect(store.read['phase']).to eq('closed')
    expect(requests.size).to eq(2)
    expect { store.arm!('account', now) }.to raise_error(Errno::EEXIST)
  end

  it 'does not submit again after a lost response and recovers the fill by UUID' do
    allow(client).to receive(:submit).and_raise(Timeout::Error)
    expect { run_worker }.to raise_error(Timeout::Error)
    expect(store.read['phase']).to eq('buying')
    request = store.read['request']
    expect(client).to receive(:order_request).with('/GetOrderState', hash_including(orderId: request, orderIdType: 'ORDER_ID_TYPE_REQUEST'))
                                             .and_return(InvestTinkoff::V2::Response.new(buy.merge('averagePositionPrice' => rub(241, 550_000_000)),
                                                                                         200))
    allow(client).to receive(:submit).and_call_original
    run_worker
    expect(requests.map { |r| r[:direction] }).to eq(['ORDER_DIRECTION_SELL'])
  end

  it 'does not duplicate a sell after an unknown result' do
    run_worker
    allow(client).to receive(:lookup).and_raise(Timeout::Error)
    expect { run_worker }.to raise_error(Timeout::Error)
    expect(store.read['phase']).to eq('selling')
    expect(requests.size).to eq(2)
  end

  it 'replaces only the unsold balance of an expired day order' do
    run_worker
    @time += 3 * 86_400 # Next weekday (Monday 2026-12-21)
    allow(client).to receive(:lookup).and_return(report('SELL', 'CANCELLED', 1))
    allow(client).to receive(:available_shares).and_return(1)
    sale['lotsRequested'] = '1'
    run_worker
    expect(requests.size).to eq(3)
    expect(requests.last).to include(quantity: '1', direction: 'ORDER_DIRECTION_SELL')
  end

  it 'consumes an unfilled attempt without placing any sale' do
    buy.merge!(report('BUY', 'CANCELLED', 0))
    2.times { run_worker }
    expect(requests.size).to eq(1)
    expect(store.read['phase']).to eq('unfilled')
  end

  it 'blocks stale, pre-activation and other variant signals' do
    expect(client).not_to receive(:account)
    worker.run([signal.merge('mode' => 'virtual_simulation'), signal.merge('eligible_for_attempt' => false),
                signal.merge('variant' => 'main'), signal.merge('recorded_at' => (now - 70).iso8601),
                signal.merge('candle_time' => (now - 120).iso8601), signal.merge('skip_reason' => 'order_book_unavailable')])
  end

  it 'does not submit on a changed account or corrupted state' do
    allow(client).to receive(:account).and_return('different')
    expect { run_worker }.to raise_error('Account changed')
    File.write(path, '{}')
    expect { run_worker }.to raise_error(KeyError)
    expect(requests).to be_empty
  end

  it 'refuses a real purchase when the account cannot cover even one lot' do
    allow(TradingLogic::StrategyHelpers).to receive(:load_positions_snapshot).and_return({ money: [rub(76)] })
    run_worker
    expect(requests).to be_empty
    expect(store.read['phase']).to eq('armed')
  end

  it 'shrinks order lots to fit available RUB below the 500 RUB cap instead of skipping' do
    allow(TradingLogic::StrategyHelpers).to receive(:load_positions_snapshot).and_return({ money: [rub(300)] })
    allow(client).to receive(:cash_lots).and_return(1)
    allow(client).to receive(:available_shares).and_return(0, 1)
    allow(client).to receive(:estimate).with('account', 'F', 1, 241.55r).and_return([241.55r, 0.73r, 242.28r])
    buy.merge!('lotsRequested' => '1', 'lotsExecuted' => '1')
    sale.merge!('lotsRequested' => '1', 'lotsExecuted' => '0')

    run_worker
    expect(requests.size).to eq(2)
    expect(requests.first).to include(quantity: '1', direction: 'ORDER_DIRECTION_BUY')
    expect(requests.last).to include(quantity: '1', direction: 'ORDER_DIRECTION_SELL')
  end

  it 'ignores margin capacity and refuses an order above cash-only limits' do
    allow(client).to receive(:cash_lots).and_call_original
    expect(client).to receive(:order_request).with('/GetMaxLots', hash_including(instrumentId: 'F')).and_return(
      InvestTinkoff::V2::Response.new({ 'currency' => 'rub', 'buyLimits' => { 'buyMaxLots' => '1' },
                                        'buyMarginLimits' => { 'buyMaxLots' => '50' } }, 200)
    )
    run_worker
    expect(requests).to be_empty
  end

  it 'does not sell into a conflicting position or buy a second time' do
    allow(client).to receive(:available_shares).and_return(0, 3)
    2.times { expect { run_worker }.to raise_error(/Position mismatch/) }
    expect(requests.size).to eq(1)
    expect(store.read['phase']).to eq('holding')
  end

  it 'blocks excessive exposure, preowned holdings, conflicting orders and commissions above budget' do
    allow(client).to receive(:available_shares).and_return(0)
    portfolio.total_amount_shares = 8900
    run_worker
    portfolio.total_amount_shares = 5000
    portfolio.positions << info
    run_worker
    portfolio.positions.clear
    allow(client).to receive(:clear_orders?).and_return(false)
    run_worker
    allow(client).to receive(:clear_orders?).and_return(true)
    allow(client).to receive(:estimate).and_return([483.10r, 17r, 500.1r])
    run_worker
    expect(requests).to be_empty
  end

  it 'skips Saturdays and Sundays (Moscow time) completely without calling the broker' do
    expect(client).not_to receive(:account)
    @time = Time.utc(2026, 12, 19, 9, 0, 15) # Saturday 12:00 MSK
    worker.run([signal])

    @time = Time.utc(2026, 12, 20, 9, 0, 15) # Sunday 12:00 MSK
    worker.run([signal])
    expect(store.read['phase']).to eq('armed')
  end

  it 'rearms automatically on the next weekday in daily mode, archiving finished trades and skipping weekends' do
    daily_worker = live::Worker.new(store: store, broker: client, market: market, clock: -> { @time }, daily: true)

    # Friday 2026-12-18: buy unfilled -> stays unfilled for the rest of Friday
    buy.merge!(report('BUY', 'CANCELLED', 0))
    daily_worker.run([signal])
    expect(store.read['phase']).to eq('unfilled')

    @time = Time.utc(2026, 12, 18, 13, 0, 15) # Same Friday
    daily_worker.run([signal])
    expect(store.read['phase']).to eq('unfilled')
    expect(requests.size).to eq(1)

    # Saturday 2026-12-19 & Sunday 2026-12-20: must NOT rearm on weekends
    @time = Time.utc(2026, 12, 19, 9, 0, 15)
    daily_worker.run([])
    expect(store.read['phase']).to eq('unfilled')

    # Monday 2026-12-21: next weekday -> archives Friday attempt and rearms!
    @time = Time.utc(2026, 12, 21, 7, 10, 15)
    daily_worker.run([])
    rearmed = store.read
    expect(rearmed['phase']).to eq('armed')
    expect(rearmed['history'].size).to eq(1)
    expect(rearmed['history'].first).to include('phase' => 'unfilled', 'ticker' => 'TEST', 'buy_day_msk' => '2026-12-18')
  end
end
