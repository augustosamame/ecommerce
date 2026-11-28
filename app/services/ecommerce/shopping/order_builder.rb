module Ecommerce
  module Shopping
    # Creates the Order for a pay link, with amounts computed on the server
    # (never posted by the browser). Follows the web checkout conventions
    # (CheckoutController#find_or_create_order): order amounts in USD cents
    # with currency "usd", OrderItems at CartItem#unit_price, coupon use
    # counted, doc_id saved on the user.
    #
    # Before creating anything it prices the cart again; if the total no
    # longer matches the link's quote, or stock ran out, it raises
    # QuoteChanged and the caller voids the link so the bot can re-quote.
    #
    # The cart is NOT closed here. It is closed when payment succeeds or the
    # PagoEfectivo code is issued (see PaymentProcessor), so a declined card
    # doesn't lose the customer's cart.
    class OrderBuilder
      class QuoteChanged < StandardError; end

      def self.call(pay_link)
        new(pay_link).call
      end

      def initialize(pay_link)
        @link = pay_link
        @user = pay_link.user
      end

      def call
        return @link.order if @link.order && @link.order.active?

        Current.platform = :whatsapp
        @link.with_lock do
          return @link.order if @link.order&.active?

          fresh = CartPricing.call(cart: @link.cart, user: @user, platform: :whatsapp,
                                   coupon_code: @link.coupon_code, district: @link.address.district, locale: @link.locale)
          check_stock!
          raise QuoteChanged, "total changed" if fresh[:total_usd_cents] != @link.amount_usd_cents
          raise QuoteChanged, "cart empty" if fresh[:lines].empty?

          order = nil
          ActiveRecord::Base.transaction do
            order = Ecommerce::Order.create!(
              user_id: @user.id,
              currency: "usd",
              amount_cents: fresh[:total_usd_cents],
              shipping_amount_cents: fresh[:shipping_usd_cents],
              discount_amount_cents: fresh[:discount_usd_cents],
              points_redeemed_amount: 0,
              stage: "stage_new",
              payment_status: "unpaid",
              status: "active",
              platform: "whatsapp",
              cart_id: @link.cart_id,
              shipping_address_id: @link.address_id,
              billing_address_id: @link.address_id,
              coupon_id: fresh[:coupon_id],
              efact_type: @link.efact_type,
              required_doc: @link.required_doc.presence || @user.doc_id,
              delivery_date: @link.delivery_date,
              delivery_window: @link.delivery_window,
              delivery_comments: delivery_comments
            )
            @link.cart.cart_items.each do |item|
              Ecommerce::OrderItem.create!(
                order_id: order.id,
                product_id: item.product_id,
                price: item.unit_price(@user),
                quantity: item.quantity,
                status: "active",
                pre_checkout: item.pre_checkout
              )
            end
            if (coupon = Ecommerce::Coupon.find_by(id: fresh[:coupon_id]))
              coupon.update!(current_uses: coupon.current_uses.to_i + 1)
            end
            @user.update!(doc_id: @link.required_doc) if @link.required_doc.present?
            @link.update!(order: order)
          end
          order
        end
      end

      private

      def check_stock!
        @link.cart.cart_items.includes(:product).each do |item|
          product = item.product
          raise QuoteChanged, "product unavailable" unless product&.active?
          next unless product.stockable
          raise QuoteChanged, "stock" if item.quantity.to_i > product.total_quantity.to_i
        end
      end

      def delivery_comments
        parts = []
        if @link.delivery_date
          option = DeliveryOptions.call(district: @link.address.district, locale: "es-PE", now: @link.created_at)
            .find { |o| o[:date] == @link.delivery_date.iso8601 && o[:window] == @link.delivery_window }
          parts << "Entrega: #{option ? option[:label] : "#{@link.delivery_date} #{@link.delivery_window}"}"
        end
        parts << @link.delivery_comments if @link.delivery_comments.present?
        parts << "Pedido por WhatsApp"
        parts.join(" · ")
      end
    end
  end
end
