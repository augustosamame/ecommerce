module Ecommerce
  module Shopping
    # The single cross-offer shown at checkout. Sources, in order:
    #   1. cross_sell_products set on a product in the cart
    #   2. products bought together with the cart's products (12 months)
    #   3. the second product of a combo the cart nearly qualifies for
    # Skips anything already in the cart, bought by the customer in the last
    # 60 days, or listed in `declined_ids`.
    class CrossSell
      def self.call(**kwargs)
        new(**kwargs).call
      end

      def initialize(cart:, user: nil, declined_ids: [], locale: I18n.locale)
        @cart = cart
        @user = user
        @declined_ids = Array(declined_ids).map(&:to_i)
        @locale = locale
      end

      # => { product: card, reason: "cross_sell"|"bought_together"|"combo" } or nil
      def call
        cart_ids = @cart.cart_items.pluck(:product_id).uniq
        return nil if cart_ids.empty?
        excluded = cart_ids + @declined_ids + recent_purchase_ids

        candidate, reason =
          [[:configured, "cross_sell"], [:bought_together, "bought_together"], [:combo_partner, "combo"]].lazy.map do |source, label|
            product = send(source, cart_ids, excluded)
            product && [product, label]
          end.find(&:itself)
        return nil unless candidate

        {
          product: ProductPresenter.new(user: @user, locale: @locale).card(candidate),
          reason: reason,
          for_product: Globalize.with_locale(@locale) { Ecommerce::Product.where(id: cart_ids).first&.name }
        }
      end

      private

      def sellable
        Ecommerce::Product.active.in_stock
      end

      def configured(cart_ids, excluded)
        sellable.where(cross_parent_id: cart_ids).where.not(id: excluded).order(:product_order).first
      end

      def bought_together(cart_ids, excluded)
        rows = Ecommerce::OrderItem.joins(:order)
          .where(ecommerce_orders: { payment_status: Ecommerce::Order.payment_statuses[:paid] })
          .where("ecommerce_orders.created_at > ?", 12.months.ago)
          .where(order_id: Ecommerce::OrderItem.where(product_id: cart_ids).select(:order_id))
          .where.not(product_id: excluded)
          .group(:product_id).order(Arel.sql("COUNT(*) DESC")).limit(10).count
        ids = rows.keys
        return nil if ids.empty?
        by_id = sellable.where(id: ids).index_by(&:id)
        ids.lazy.map { |id| by_id[id] }.find(&:itself)
      end

      def combo_partner(cart_ids, excluded)
        combo = Ecommerce::ComboDiscount.active.where(product_id_1: cart_ids).where.not(product_id_2: nil)
          .where.not(product_id_2: excluded).where(inject_product_two: [false, nil]).order(:id).first
        combo && sellable.find_by(id: combo.product_id_2)
      end

      def recent_purchase_ids
        return [] unless @user
        Ecommerce::OrderItem.joins(:order)
          .where(ecommerce_orders: { user_id: @user.id, payment_status: Ecommerce::Order.payment_statuses[:paid] })
          .where("ecommerce_orders.created_at > ?", 60.days.ago)
          .distinct.pluck(:product_id)
      end
    end
  end
end
