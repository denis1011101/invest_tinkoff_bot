# frozen_string_literal: true

require 'spec_helper'
require_relative '../../lib/rocket'

RSpec.describe 'TradingLogic::Rocket core' do
  describe TradingLogic::Rocket::Money do
    it 'parses integers, strings, floats, protobuf quotations and REST hashes into exact Rationals' do
      expect(described_class.to_r(10)).to eq(Rational(10))
      expect(described_class.to_r('123.45')).to eq(Rational(12_345, 100))
      expect(described_class.to_r(12.34)).to eq(Rational(1234, 100))
      expect(described_class.to_r(OpenStruct.new(units: 100, nano: 250_000_000))).to eq(Rational(401, 4))
      expect(described_class.to_r({ 'units' => '50', 'nano' => 50_000_000 })).to eq(Rational(1001, 20))
      expect(described_class.to_r('not_a_number')).to be_nil
      expect(described_class.to_r(Float::NAN)).to be_nil
    end

    it 'rounds fees up to kopecks conservatively and aligns prices to ticks' do
      # 100.00 * 0.003 = 0.30
      expect(described_class.fee(Rational(100), Rational(3, 1000))).to eq(Rational(30, 100))
      # 10.01 * 0.003 = 0.03003 -> 0.04
      expect(described_class.fee(Rational(1001, 100), Rational(3, 1000))).to eq(Rational(4, 100))
      expect(described_class.ceil_to_tick(Rational(10_001, 100), Rational(5, 100))).to eq(Rational(10_005, 100))
      expect(described_class.floor_to_tick(Rational(10_004, 100), Rational(5, 100))).to eq(Rational(10_000, 100))
      expect(described_class.on_tick?(Rational(10_005, 100), Rational(5, 100))).to be(true)
      expect(described_class.on_tick?(Rational(10_001, 100), Rational(5, 100))).to be(false)
      expect(described_class.dump(Rational(10_050, 100))).to eq('100.5')
      expect(described_class.rub(Rational(1234, 100), signed: true)).to eq('+12.34')
    end
  end

  describe TradingLogic::Rocket::Clock do
    it 'computes Moscow day_key, detects weekends (Sat/Sun MSK) and rolls week on Monday MSK' do
      friday_late_msk = Time.utc(2026, 8, 14, 20, 59, 59)  # 23:59:59 MSK Friday
      saturday_start_msk = Time.utc(2026, 8, 14, 21, 0, 0) # 00:00:00 MSK Saturday
      sunday_late_msk = Time.utc(2026, 8, 16, 20, 59, 59)  # 23:59:59 MSK Sunday
      monday_start_msk = Time.utc(2026, 8, 16, 21, 0, 0)   # 00:00:00 MSK Monday 2026-08-17

      expect(described_class.day_key(friday_late_msk)).to eq('2026-08-14')
      expect(described_class.day_key(saturday_start_msk)).to eq('2026-08-15')
      expect(described_class.weekend?(friday_late_msk)).to be(false)
      expect(described_class.weekend?(saturday_start_msk)).to be(true)
      expect(described_class.weekend?(sunday_late_msk)).to be(true)
      expect(described_class.weekend?(monday_start_msk)).to be(false)

      expect(described_class.in_session?(Time.utc(2026, 8, 15, 9, 0))).to be(false)
      expect(described_class.session_possible?(Time.utc(2026, 8, 15, 7, 0), Time.utc(2026, 8, 16, 15, 0))).to be(false)
      expect(described_class.week_key(sunday_late_msk)).to eq('2026-08-10')
      expect(described_class.week_key(monday_start_msk)).to eq('2026-08-17')
    end

    it 'detects single MOEX session windows and rejects cross-session windows' do
      # Main session: 07:00-15:45 UTC (10:00-18:45 MSK)
      start_main = described_class.session_start_for_window(Time.utc(2026, 8, 17, 7, 30), Time.utc(2026, 8, 17, 7, 33))
      expect(start_main).to eq(Time.utc(2026, 8, 17, 7, 0))

      # Bridges morning (ends 06:50 UTC) -> main (starts 07:00 UTC)
      expect(described_class.session_start_for_window(Time.utc(2026, 8, 17, 6, 48), Time.utc(2026, 8, 17, 7, 2))).to be_nil
    end
  end

  describe TradingLogic::Rocket::Config do
    it 'exposes the three independent variants and keeps Telegram off by default' do
      cfg = described_class.new('TELEGRAM_BOT_TOKEN' => 'tok', 'TELEGRAM_CHAT_ID' => '123')
      expect(cfg.variants.map { |v| [v.key, v.growth_pct, v.volume_multiple, v.target_pct] }).to eq(
        [
          %w[main 1 4 1],
          %w[sensitive 0.75 3 0.8],
          %w[strict 1.5 5 1.5]
        ]
      )
      expect(cfg.fee_rate).to eq(Rational(3, 1000))
      expect(cfg.attempt_budget).to eq(Rational(500))
      expect(cfg.cost_ceiling).to eq(Rational(2000))
      expect(cfg.telegram_ready?).to be(false)
    end

    it 'enables Telegram only when ROCKET_TELEGRAM=1 and validates fee/ceiling parameters' do
      cfg = described_class.new(
        'ROCKET_TELEGRAM' => '1',
        'ROCKET_TELEGRAM_BOT_TOKEN' => 'tok',
        'ROCKET_TELEGRAM_CHAT_ID' => '42',
        'ROCKET_FEE_RATE' => '0.005'
      )
      expect(cfg.telegram_ready?).to be(true)
      expect(cfg.fee_rate).to eq(Rational(5, 1000))

      expect { described_class.new('ROCKET_FEE_RATE' => '-0.01') }.to raise_error(described_class::Invalid)
      expect { described_class.new('ROCKET_COST_CEILING_RUB' => '100', 'ROCKET_ATTEMPT_BUDGET_RUB' => '500') }
        .to raise_error(described_class::Invalid)
      expect { described_class.new('ROCKET_EXIT_FILL_MODE' => 'invalid') }.to raise_error(described_class::Invalid)
    end
  end
end
