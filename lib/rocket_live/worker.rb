# frozen_string_literal: true

require_relative 'entry'

module TradingLogic
  module RocketLive
    class Worker
      Money = Rocket::Money
      TERMINAL = %w[closed unfilled].freeze

      def initialize(store:, broker:, market:, clock: -> { Time.now.utc }, daily: false)
        @store = store
        @broker = broker
        @market = market
        @clock = clock
        @daily = daily
      end

      def run(signals)
        now = @clock.call
        return if Rocket::Clock.weekend?(now)

        @trade = @store.read
        maybe_rearm_for_new_day!(now) if @daily && TERMINAL.include?(@trade.fetch('phase'))
        return if TERMINAL.include?(@trade.fetch('phase'))

        fresh = signals.select { |s| Entry.fresh?(s, @trade, now) } if @trade['phase'] == 'armed'
        return if fresh&.empty?

        @id = @broker.account
        raise 'Account changed' unless Digest::SHA256.hexdigest(@id) == @trade.fetch('account')

        case @trade.fetch('phase')
        when 'armed'
          buy(fresh)
        when 'buying', 'selling'
          # Includes a crash or timeout during submission. Never retry a POST on uncertainty.
          reconcile(@broker.lookup(@id, @trade))
        end
        sell if @trade['phase'] == 'holding'
      end

      private

      def maybe_rearm_for_new_day!(now)
        last_day = @store.last_activity_day_msk(@trade)
        return unless last_day && Rocket::Clock.day_key(now) > last_day

        @trade = @store.rearm_next_day!(@trade, now)
        puts "Rocket live rearmed for weekday #{Rocket::Clock.day_key(now)} (MSK)"
      end

      def buy(rows)
        entry = Entry.new(@broker, @id, @market, clock: @clock)
        rows.each do |row|
          plan = entry.prepare(row, @trade)
          unless plan && Entry.fresh?(row, @trade, @clock.call)
            puts "Rocket live skipped #{row['ticker']} at #{row['recorded_at']}: market or account checks"
            next
          end
          @trade.merge!(plan)
          @trade['buy_day'] = @clock.call.utc.strftime('%F')
          @trade['buy_day_msk'] = Rocket::Clock.day_key(@clock.call)
          submit('buying')
          break
        end
      end

      def sell
        figi = @trade.fetch('figi')
        lots = @trade.fetch('remaining')
        raise 'Invalid exit size' unless lots.positive? && lots <= @trade.fetch('lots')

        info = @market.instrument_info(ticker: @trade.fetch('ticker'))
        return unless info && info.figi == figi && info.lot == @trade.fetch('lot') && info.api_trade_available && info.sell_available
        return unless info.trading_status.to_s.include?('NORMAL_TRADING') && @market.session_open?(exchange: info.exchange, now: @clock.call)[:open]

        target = Rational(@trade.fetch('target'))
        raise 'Unexpected sell price' unless target == Money.ceil_to_tick(Rational(@trade.fetch('fill')) * 1.008r, info.min_price_increment)

        return unless @broker.clear_orders?(@id, figi, buying: false)

        raise 'Position mismatch, sale deferred' unless @broker.available_shares(@id, figi) == lots * info.lot

        book = @market.order_book(figi: figi, depth: 1)
        return unless book && book.figi == figi && book.limit_up&.positive? && book.limit_down&.positive?
        return unless target.between?(book.limit_down, book.limit_up)

        submit('selling')
      end

      def submit(phase)
        @trade.merge!('phase' => phase, 'request' => SecureRandom.uuid, 'submitted_at' => @clock.call.utc.iso8601(6))
        @trade.delete('order_id')
        @store.save!(@trade)
        response = @broker.submit(@id, @trade)
        @trade['order_id'] = response.fetch('orderId')
        @store.save!(@trade)
        puts "Rocket live #{phase} #{@trade['ticker']} #{@trade['remaining']} lots"
        reconcile(response, posted: true)
      end

      def reconcile(result, posted: false)
        buying = @trade['phase'] == 'buying'
        validate_order!(result, buying)
        status = result.fetch('executionReportStatus').delete_prefix('EXECUTION_REPORT_STATUS_')
        done = Integer(result.fetch('lotsExecuted'))
        requested = @trade.fetch('remaining')
        raise 'Invalid fill count' unless done.between?(0, requested)
        raise 'Inconsistent fill' if status == 'FILL' && done != requested

        return if %w[NEW PARTIALLYFILL].include?(status)

        raise 'Unknown status' unless %w[FILL CANCELLED REJECTED].include?(status)

        if buying
          record_buy(result, posted, done)
        else
          record_sell(status, done, result)
        end
        @store.save!(@trade)
        puts "Rocket live #{@trade['ticker']} #{@trade['phase']} #{status} executed=#{done} remaining=#{@trade['remaining']}"
      end

      def validate_order!(result, buying)
        raise 'Wrong instrument' unless result.fetch('figi') == @trade.fetch('figi')
        raise 'Wrong direction' unless result.fetch('direction') == (buying ? 'ORDER_DIRECTION_BUY' : 'ORDER_DIRECTION_SELL')
        raise 'Wrong order type' unless result.fetch('orderType') == 'ORDER_TYPE_LIMIT'
        raise 'Wrong size' unless Integer(result.fetch('lotsRequested')) == @trade.fetch('remaining')
        raise 'Wrong order' if @trade['order_id'] && result.fetch('orderId') != @trade['order_id']
        raise 'Wrong request' if result['orderRequestId'].to_s != '' && result['orderRequestId'] != @trade['request']
      end

      def record_buy(result, posted, done)
        @trade['remaining'] = done
        if done.zero?
          @trade['phase'] = 'unfilled'
          @trade['closed_at'] = @clock.call.utc.iso8601(6)
          return
        end

        quote = result.fetch(posted ? 'executedOrderPrice' : 'averagePositionPrice')
        fill = Money.to_r(quote)
        raise 'Bad buy fill' unless quote.fetch('currency') == 'rub' && fill&.positive? && fill <= Rational(@trade.fetch('limit'))

        target = Money.ceil_to_tick(fill * 1.008r, Rational(@trade.fetch('tick')))
        @trade.merge!('phase' => 'holding', 'fill' => Money.dump(fill), 'target' => Money.dump(target),
                      'buy_request' => @trade.fetch('request'), 'buy_order' => result.fetch('orderId'))
      end

      def record_sell(status, done, result = nil)
        # Repost only the unsold balance of a confirmed expired DAY order.
        remaining = @trade.fetch('remaining') - done
        if remaining.zero?
          @trade['phase'] = 'closed'
          @trade['closed_at'] = @clock.call.utc.iso8601(6)
          @trade['sell_order'] = @trade['order_id'] if @trade['order_id']
          @trade['exit_price'] = extract_exit_price(result) || @trade['target']
        elsif status == 'CANCELLED' && Rocket::Clock.msk(@clock.call).to_date > Rocket::Clock.msk(Time.iso8601(@trade.fetch('submitted_at'))).to_date
          @trade['phase'] = 'holding'
        else
          raise 'Exit cancelled or rejected, verify order before resuming'
        end
        @trade['remaining'] = remaining
      end

      def extract_exit_price(result)
        return nil unless result.is_a?(Hash)

        quote = result['averagePositionPrice'] || result['executedOrderPrice']
        price = Money.to_r(quote)
        Money.dump(price) if price&.positive?
      end
    end
  end
end
