# frozen_string_literal: true

require 'invest_tinkoff'
require_relative '../broker_tls'
require_relative '../rocket'
require_relative 'state'

module TradingLogic
  module RocketLive
    # The gem's public post_order wrapper cannot specify timeInForce or look up
    # a request UUID after a lost response. Keep those REST extensions local.
    class Broker < InvestTinkoff::V2::Client
      BrokerTls.apply!(self)
      default_timeout 8

      def account
        list = grpc_users.accounts.accounts
        raise 'Expected a single brokerage account' unless list.size == 1

        a = list.first
        raise 'Account unavailable' unless a.status.to_s == 'ACCOUNT_STATUS_OPEN' && a.type.to_s == 'ACCOUNT_TYPE_TINKOFF'
        raise 'Trading unavailable' unless a.access_level.to_s == 'ACCOUNT_ACCESS_LEVEL_FULL_ACCESS'

        a.id
      end

      def estimate(id, figi, lots, price)
        result = payload(order_request('/GetOrderPrice', terms(id, figi, lots, price, 'BUY')))
        raise 'Invalid broker estimate' unless Integer(result.fetch('lotsRequested')) == lots

        %w[initialOrderAmount executedCommission totalOrderAmount].map do |key|
          amount = result.fetch(key)
          raise 'Invalid currency' unless amount.fetch('currency') == 'rub'

          Rocket::Money.to_r(amount)
        end
      end

      def cash_lots(id, figi, price)
        params = terms(id, figi, 1, price, 'BUY').slice(:accountId, :instrumentId, :price)
        result = payload(order_request('/GetMaxLots', params))
        raise 'Invalid currency' unless result.fetch('currency').downcase == 'rub'

        Integer(result.fetch('buyLimits').fetch('buyMaxLots'))
      end

      def submit(id, trade)
        buying = trade.fetch('phase') == 'buying'
        raise 'Invalid live phase' unless buying || trade['phase'] == 'selling'

        side = buying ? 'BUY' : 'SELL'
        price = Rational(trade.fetch(buying ? 'limit' : 'target'))
        params = terms(id, trade.fetch('figi'), trade.fetch('remaining'), price, side)
        params.merge!(orderId: trade.fetch('request'), orderType: 'ORDER_TYPE_LIMIT', confirmMarginTrade: false,
                      timeInForce: buying ? 'TIME_IN_FORCE_FILL_OR_KILL' : 'TIME_IN_FORCE_DAY')
        payload(order_request('/PostOrder', params))
      end

      def lookup(id, trade)
        params = { accountId: id, orderId: trade.fetch('request'), orderIdType: 'ORDER_ID_TYPE_REQUEST' }
        params.merge!(orderId: trade['order_id'], orderIdType: 'ORDER_ID_TYPE_EXCHANGE') if trade['order_id']
        payload(order_request('/GetOrderState', params))
      end

      def clear_orders?(id, figi, buying: true)
        active = grpc_orders.get_orders(account_id: id).orders
        return false if active.any? { |o| o.figi.empty? || o.figi == figi || (buying && o.direction.to_s == 'ORDER_DIRECTION_BUY') }

        stops = payload(stop_orders(account_id: id)).fetch('stopOrders')
        stops.none? { |o| o.fetch('figi') == figi }
      end

      def available_shares(id, figi)
        data = payload(positions(account_id: id))
        raise 'Position limits not loaded' unless data.fetch('limitsLoadingInProgress') == false

        items = data.fetch('securities').select { |s| s.fetch('figi') == figi }
        return 0 if items.empty?
        raise 'Ambiguous or blocked holding' unless items.one? && Integer(items.first.fetch('blocked')).zero?

        Integer(items.first.fetch('balance'))
      end

      private

      def terms(id, figi, lots, price, side)
        raise 'Bad order' unless lots.is_a?(Integer) && lots.positive? && price.positive? && (price * 1_000_000_000).denominator == 1

        { accountId: id, instrumentId: figi, quantity: lots.to_s, direction: "ORDER_DIRECTION_#{side}",
          price: { units: price.floor.to_s, nano: ((price - price.floor) * 1_000_000_000).to_i } }
      end

      def payload(response)
        raise "Broker HTTP #{response.http_code}" unless response.success?

        response.payload
      end
    end
  end
end
