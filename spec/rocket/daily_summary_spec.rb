# frozen_string_literal: true

require 'json'
require 'tmpdir'
require 'spec_helper'
require_relative '../../lib/rocket'
require_relative '../../lib/daily_trade_report'
require_relative '../../lib/daily_report_delivery'

RSpec.describe TradingLogic::Rocket::DailySummary do
  let(:from_utc) { Time.utc(2026, 12, 17, 16, 0, 0) }
  let(:to_utc) { Time.utc(2026, 12, 18, 16, 0, 0) }

  def build_sample_state(store)
    state = store.default_state
    state['price_history'] << { 'at' => '2026-12-18T15:55:00Z', 'prices' => { 'FIGI_VKCO' => '240' } }

    state['variants']['main']['attempts'] << {
      'attempt_id' => 'a1', 'day_key' => '2026-12-18', 'ticker' => 'VKCO', 'figi' => 'FIGI_VKCO',
      'status' => 'filled', 'filled_lots' => 2, 'fill_price' => '236.35', 'sell_limit_price' => '238.75',
      'submitted_at' => '2026-12-18T10:00:00Z', 'resolved_at' => '2026-12-18T10:00:03Z'
    }
    state['variants']['main']['open_positions'] << {
      'position_id' => 'p1', 'ticker' => 'VKCO', 'figi' => 'FIGI_VKCO',
      'lots' => 2, 'shares' => 2, 'fill_price' => '236.35', 'sell_limit_price' => '238.75',
      'buy_total_cost' => '474.12', 'opened_at' => '2026-12-18T10:00:03Z'
    }

    state['variants']['sensitive']['closed_positions'] << {
      'position_id' => 'p2', 'ticker' => 'SBER', 'figi' => 'FIGI_SBER',
      'lots' => 1, 'shares' => 1, 'fill_price' => '250', 'exit_price' => '252',
      'buy_total_cost' => '250.75', 'realized_net_pnl' => '0.49',
      'opened_at' => '2026-12-18T08:00:00Z', 'exited_at' => '2026-12-18T09:00:00Z'
    }

    state['variants']['strict']['attempts'] << {
      'attempt_id' => 'a3', 'day_key' => '2026-12-18', 'ticker' => 'ALRS', 'figi' => 'FIGI_ALRS',
      'status' => 'unfilled', 'reason' => 'price_moved_away',
      'submitted_at' => '2026-12-18T11:00:00Z', 'resolved_at' => '2026-12-18T11:00:02Z'
    }
    state
  end

  it 'summarizes 24h virtual activity, open stuck cost, unrealized and realized P&L per variant' do
    Dir.mktmpdir do |dir|
      state_path = File.join(dir, 'rocket_state.json')
      sig_path = File.join(dir, 'rocket_signals.jsonl')
      store = TradingLogic::Rocket::StateStore.new(state_path: state_path)
      store.save(build_sample_state(store))

      File.write(sig_path, [
        JSON.generate(mode: 'virtual_simulation', recorded_at: '2026-12-18T10:00:00Z', variant: 'main'),
        JSON.generate(mode: 'virtual_simulation', recorded_at: '2026-12-18T11:00:00Z', variant: 'strict'),
        JSON.generate(mode: 'virtual_simulation', recorded_at: '2026-12-16T10:00:00Z', variant: 'main'), # outside window
        JSON.generate(mode: 'market_signal', recorded_at: '2026-12-18T10:05:00Z', variant: 'sensitive')  # non-virtual
      ].join("\n"))

      summary = described_class.new(state_path: state_path, signal_log_path: sig_path)
                               .build(from: from_utc, to: to_utc, current: true)
      expect(summary[:ok]).to be(true)

      main = summary[:variants].find { |v| v[:key] == 'main' }
      expect(main[:signals_24h]).to eq(1)
      expect(main[:filled_24h]).to eq(1)
      expect(main[:open_count]).to eq(1)
      expect(main[:stuck_cost]).to eq(474.12)
      # Mark price from price_history fallback: 240 * 2 = 480, sell fee = 1.44 -> 480 - 1.44 - 474.12 = +4.44
      expect(main[:unrealized_net_pnl]).to eq(4.44)

      sens = summary[:variants].find { |v| v[:key] == 'sensitive' }
      expect(sens[:closed_24h]).to eq(1)
      expect(sens[:realized_24h]).to eq(0.49)
      expect(sens[:realized_total]).to eq(0.49)

      text = described_class.format(summary).join("\n")
      expect(text).to include('🚀 Ракета (виртуально, без реальных сделок; варианты независимы):')
      expect(text).to include('• main (1%/x4/+1%):')
      expect(text).to include('нереал. +4.44 ₽')
      expect(text).to include('BUY VKCO ×2л @ 236.35 (лимит 238.75)')
      expect(text).to include('SELL SBER ×1л @ 252 (+0.49 ₽)')
      expect(text).to include('UNFILLED ALRS (price_moved_away)')
    end
  end

  it 'returns nil when state file is absent and degrades gracefully when corrupted' do
    Dir.mktmpdir do |dir|
      missing = File.join(dir, 'absent.json')
      expect(described_class.new(state_path: missing).build(from: from_utc, to: to_utc)).to be_nil

      broken = File.join(dir, 'broken.json')
      File.write(broken, '{corrupted')
      res = described_class.new(state_path: broken).build(from: from_utc, to: to_utc)
      expect(res).to eq({ ok: false, reason: :state_unavailable })
      expect(described_class.format(res).join("\n")).to include('н/д (состояние недоступно)')
    end
  end
end
