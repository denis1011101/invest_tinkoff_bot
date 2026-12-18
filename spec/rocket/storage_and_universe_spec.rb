# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'spec_helper'
require_relative '../../lib/rocket'

RSpec.describe 'TradingLogic::Rocket storage, universe and read-only market data' do
  let(:now) { Time.utc(2026, 8, 17, 9, 0, 0) } # 12:00 MSK Monday

  describe TradingLogic::Rocket::StateStore do
    it 'saves atomically and loads valid state' do
      Dir.mktmpdir do |dir|
        state_path = File.join(dir, 'rocket_state.json')
        lock_path = File.join(dir, 'rocket.lock')
        store = described_class.new(state_path: state_path, lock_path: lock_path)

        state = store.load
        expect(state['variants'].keys).to contain_exactly('main', 'sensitive', 'strict')

        state['last_run_minute'] = '2026-08-17T12:00+03:00'
        store.save(state)

        expect(Dir.glob(File.join(dir, '*.tmp.*'))).to be_empty
        reloaded = store.load
        expect(reloaded['last_run_minute']).to eq('2026-08-17T12:00+03:00')
      end
    end

    it 'fails closed on corrupted state without resetting or overwriting the file' do
      Dir.mktmpdir do |dir|
        state_path = File.join(dir, 'rocket_state.json')
        store = described_class.new(state_path: state_path, lock_path: File.join(dir, 'rocket.lock'))

        File.write(state_path, '{"schema_version": 1, "variants": {')
        expect { store.load }.to raise_error(described_class::CorruptedStateError)
        expect(File.read(state_path)).to eq('{"schema_version": 1, "variants": {')

        # Missing variant key -> also corrupted
        File.write(state_path, JSON.generate('schema_version' => 1, 'price_history' => [], 'variants' => {}))
        expect { store.load }.to raise_error(described_class::CorruptedStateError)

        # Invalid open position cost -> also corrupted
        bad_state = store.default_state
        bad_state['variants']['main']['open_positions'] << { 'buy_total_cost' => 'broken' }
        File.write(state_path, JSON.generate(bad_state))
        expect { store.load }.to raise_error(described_class::CorruptedStateError)
      end
    end

    it 'prevents parallel runs via non-blocking flock' do
      Dir.mktmpdir do |dir|
        lock_path = File.join(dir, 'rocket.lock')
        store = described_class.new(state_path: File.join(dir, 'state.json'), lock_path: lock_path)

        File.open(lock_path, File::RDWR | File::CREAT, 0o600) do |held|
          expect(held.flock(File::LOCK_EX | File::LOCK_NB)).to eq(0)
          expect { store.with_lock { :never } }.to raise_error(described_class::LockBusyError)
        end

        expect(store.with_lock { :acquired }).to eq(:acquired)
      end
    end

    it 'seamlessly migrates legacy attempts_by_week state files to attempts_by_day on load' do
      Dir.mktmpdir do |dir|
        state_path = File.join(dir, 'rocket_state.json')
        store = described_class.new(state_path: state_path, lock_path: File.join(dir, 'rocket.lock'))

        legacy = {
          'schema_version' => 1,
          'mode' => 'virtual_simulation',
          'last_run_minute' => '2026-12-18T19:00+03:00',
          'last_run_at' => '2026-12-18T16:00:00Z',
          'price_history' => [],
          'variants' => %w[main sensitive strict].to_h do |key|
            legacy_week = { '2026-12-14' => { 'ticker' => 'VKCO', 'status' => 'filled', 'submitted_at' => '2026-12-16T09:00:00Z' } }
            [key, {
              'attempts_by_week' => key == 'main' ? legacy_week : {},
              'reserved_orders' => [],
              'open_positions' => [],
              'closed_positions' => [],
              'attempts' => [],
              'signal_cooldowns' => {},
              'stats' => { 'signals_count' => 0, 'attempts_count' => 0, 'filled_count' => 0, 'unfilled_count' => 0, 'closed_count' => 0 }
            }]
          end
        }
        File.write(state_path, JSON.generate(legacy))

        loaded = store.load
        expect(loaded['variants']['main']['attempts_by_day'].keys).to eq(['2026-12-16'])
        expect(loaded['variants']['main']['attempts_by_day']['2026-12-16']['ticker']).to eq('VKCO')
        expect(loaded['variants']['sensitive']['attempts_by_day']).to eq({})
      end
    end
  end

  describe TradingLogic::Rocket::Universe do
    def write_caches(dir, market_updated_at:, moex_updated_at:, market_instruments:, moex_instruments:, index: 'IMOEX')
      market_path = File.join(dir, 'market.json')
      moex_path = File.join(dir, 'moex.json')
      File.write(market_path, JSON.generate('updated_at' => market_updated_at, 'instruments' => market_instruments))
      File.write(moex_path, JSON.generate('updated_at' => moex_updated_at, 'index' => index, 'instruments' => moex_instruments))
      [market_path, moex_path]
    end

    it 'intersects fresh caches and keeps only tradable RUB TQBR IMOEX shares with positive lot/price' do
      Dir.mktmpdir do |dir|
        fresh_ts = (now - 3600).iso8601
        market_instruments = [
          {
            'ticker' => 'AAA', 'figi' => 'FIGI_AAA', 'class_code' => 'TQBR', 'currency' => 'rub',
            'lot' => 10, 'price' => 25.0, 'api_trade_available_flag' => true,
            'buy_available_flag' => true, 'sell_available_flag' => true
          },
          {
            'ticker' => 'USDX', 'figi' => 'FIGI_USD', 'class_code' => 'TQBR', 'currency' => 'usd',
            'lot' => 1, 'price' => 10.0, 'api_trade_available_flag' => true,
            'buy_available_flag' => true, 'sell_available_flag' => true
          },
          {
            'ticker' => 'NOSL', 'figi' => 'FIGI_NOSL', 'class_code' => 'TQBR', 'currency' => 'rub',
            'lot' => 1, 'price' => 10.0, 'api_trade_available_flag' => true,
            'buy_available_flag' => true, 'sell_available_flag' => false
          },
          {
            'ticker' => 'OUT', 'figi' => 'FIGI_OUT', 'class_code' => 'TQBR', 'currency' => 'rub',
            'lot' => 1, 'price' => 10.0, 'api_trade_available_flag' => true,
            'buy_available_flag' => true, 'sell_available_flag' => true
          }
        ]
        moex_instruments = [{ 'secid' => 'AAA' }, { 'secid' => 'USDX' }, { 'secid' => 'NOSL' }]
        market_path, moex_path = write_caches(
          dir, market_updated_at: fresh_ts, moex_updated_at: fresh_ts,
               market_instruments: market_instruments, moex_instruments: moex_instruments
        )

        res = described_class.load(market_cache_path: market_path, moex_index_cache_path: moex_path, max_age_hours: 72, now: now)
        expect(res[:ok]).to be(true)
        expect(res[:instruments].map { |i| i[:ticker] }).to eq(['AAA'])
      end
    end

    it 'rejects stale caches or wrong index name' do
      Dir.mktmpdir do |dir|
        stale_ts = (now - (80 * 3600)).iso8601
        fresh_ts = (now - 3600).iso8601
        valid_row = {
          'ticker' => 'AAA', 'figi' => 'FIGI_AAA', 'class_code' => 'TQBR', 'currency' => 'rub',
          'lot' => 1, 'price' => 100.0, 'api_trade_available_flag' => true,
          'buy_available_flag' => true, 'sell_available_flag' => true
        }

        market_path, moex_path = write_caches(
          dir, market_updated_at: stale_ts, moex_updated_at: fresh_ts,
               market_instruments: [valid_row], moex_instruments: [{ 'secid' => 'AAA' }]
        )
        res = described_class.load(market_cache_path: market_path, moex_index_cache_path: moex_path, max_age_hours: 72, now: now)
        expect(res[:ok]).to be(false)
        expect(res[:reason]).to eq('market_cache_stale')

        market_path, moex_path = write_caches(
          dir, market_updated_at: fresh_ts, moex_updated_at: fresh_ts,
               market_instruments: [valid_row], moex_instruments: [{ 'secid' => 'AAA' }], index: 'RTSI'
        )
        res = described_class.load(market_cache_path: market_path, moex_index_cache_path: moex_path, max_age_hours: 72, now: now)
        expect(res[:ok]).to be(false)
        expect(res[:reason]).to eq('unexpected_index')
      end
    end
  end

  describe TradingLogic::Rocket::MarketData do
    it 'reads quotes, chunked candles, REST order book and share metadata without ever touching order APIs' do
      grpc_md = double('grpc_market_data')
      grpc_ins = double('grpc_instruments')
      client = double('read_only_broker_client', grpc_market_data: grpc_md, grpc_instruments: grpc_ins)

      expect(grpc_md).to receive(:last_prices).with(figis: %w[F1 F2]).and_return(
        OpenStruct.new(last_prices: [
                         OpenStruct.new(figi: 'F1', price: OpenStruct.new(units: 100, nano: 500_000_000), time: now)
                       ])
      )
      expect(grpc_md).to receive(:candles).twice.and_return(
        OpenStruct.new(candles: [
                         OpenStruct.new(
                           time: Time.utc(2026, 8, 17, 7, 10), open: OpenStruct.new(units: 100, nano: 0),
                           high: OpenStruct.new(units: 101, nano: 0), low: OpenStruct.new(units: 99, nano: 0),
                           close: OpenStruct.new(units: 100, nano: 500_000_000), volume: 50, is_complete: true
                         )
                       ])
      )
      expect(client).to receive(:order_book).with(figi: 'F1', depth: 10).and_return(
        OpenStruct.new(
          success?: true,
          payload: {
            'figi' => 'F1',
            'bids' => [{ 'price' => { 'units' => '100', 'nano' => 0 }, 'quantity' => '12' }],
            'asks' => [{ 'price' => { 'units' => '100', 'nano' => 100_000_000 }, 'quantity' => '8' }],
            'limitUp' => { 'units' => '110', 'nano' => 0 },
            'orderbookTs' => now.iso8601
          }
        )
      )
      expect(grpc_ins).to receive(:share_by_ticker).once.with(ticker: 'AAA', class_code: 'TQBR').and_return(
        OpenStruct.new(instrument: OpenStruct.new(
          ticker: 'AAA', figi: 'F1', uid: 'U1', lot: 1, currency: 'rub', class_code: 'TQBR',
          exchange: 'MOEX', min_price_increment: OpenStruct.new(units: 0, nano: 10_000_000),
          api_trade_available_flag: true, buy_available_flag: true, sell_available_flag: true,
          trading_status: 'SECURITY_TRADING_STATUS_NORMAL_TRADING'
        ))
      )

      md = described_class.new(client)
      prices = md.last_prices(%w[F1 F2])
      expect(prices['F1'][:price]).to eq(Rational(201, 2))

      # >23h range across Mon-Tue triggers chunking into 2 requests and deduplication
      candles = md.candles_1m(figi: 'F1', from: Time.utc(2026, 8, 17, 8, 0), to: Time.utc(2026, 8, 18, 9, 0))
      expect(candles.size).to eq(1)

      book = md.order_book(figi: 'F1', depth: 10)
      expect(book.bids.first.price).to eq(Rational(100))
      expect(book.asks.first.price).to eq(Rational(1001, 10))
      expect(book.limit_up).to eq(Rational(110))

      info = md.instrument_info(ticker: 'AAA')
      expect(md.tradable_instrument?(info)).to be(true)
      # Second call hits in-memory cache
      expect(md.instrument_info(ticker: 'AAA')).to equal(info)
    end

    it 'reports failure status and partial safe_checked_until when candles_1m_result encounters API errors' do
      grpc_md = double('grpc_market_data')
      client = double('read_only_client', grpc_market_data: grpc_md)
      md = described_class.new(client)

      # Single-chunk failure -> ok: false, safe_checked_until: nil
      allow(grpc_md).to receive(:candles).and_raise(StandardError, 'deadline exceeded')
      failed = md.candles_1m_result(figi: 'F1', from: Time.utc(2026, 8, 17, 8, 0), to: Time.utc(2026, 8, 17, 9, 0))
      expect(failed[:ok]).to be(false)
      expect(failed[:candles]).to be_empty
      expect(failed[:safe_checked_until]).to be_nil

      # Multi-chunk across Mon-Tue: first chunk succeeds, second fails -> safe_checked_until stops at end of chunk 1
      t0 = Time.utc(2026, 8, 17, 8, 0)
      t1 = t0 + described_class::MAX_1M_CHUNK_SEC
      t2 = Time.utc(2026, 8, 18, 9, 0)
      call_count = 0
      allow(grpc_md).to receive(:candles) do
        call_count += 1
        raise StandardError, 'unavailable' if call_count == 2

        OpenStruct.new(candles: [])
      end

      partial = md.candles_1m_result(figi: 'F1', from: t0, to: t2)
      expect(partial[:ok]).to be(false)
      expect(partial[:safe_checked_until]).to eq(t1)
    end

    it 'treats candles missing is_complete as incomplete (fail-closed)' do
      grpc_md = double('grpc_market_data')
      client = double('read_only_client', grpc_market_data: grpc_md)
      md = described_class.new(client)

      q = OpenStruct.new(units: 100, nano: 0)
      allow(grpc_md).to receive(:candles).and_return(
        OpenStruct.new(candles: [
                         OpenStruct.new(time: Time.utc(2026, 8, 17, 8, 1), open: q, high: q, low: q, close: q, volume: 10),
                         OpenStruct.new(time: Time.utc(2026, 8, 17, 8, 2), open: q, high: q, low: q, close: q, volume: 10, is_complete: false),
                         OpenStruct.new(time: Time.utc(2026, 8, 17, 8, 3), open: q, high: q, low: q, close: q, volume: 10, is_complete: true)
                       ])
      )

      candles = md.candles_1m(figi: 'F1', from: Time.utc(2026, 8, 17, 8, 0), to: Time.utc(2026, 8, 17, 8, 10))
      expect(candles.map(&:complete)).to eq([false, false, true])
    end
  end
end
