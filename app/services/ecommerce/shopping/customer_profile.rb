module Ecommerce
  module Shopping
    # What the WhatsApp shopper knows about a returning customer: every paid
    # order (aggregated per product, so the bot can suggest from the whole
    # history and not only the last order), invoicing data and addresses with
    # the delivery instructions last used for each one.
    class CustomerProfile
      HISTORY_LIMIT = 80
      RECENT_ORDERS = 5
      ADDRESS_LIMIT = 10

      def self.call(user, locale: I18n.locale)
        new(user, locale: locale).call
      end

      # The newest special delivery instructions used for an address: what the
      # customer typed in the shopper (kept clean on the pay link) or at the
      # web checkout (orders.delivery_comments). WhatsApp orders are skipped on
      # the order side because their delivery_comments also carry the window
      # and the "Pedido por WhatsApp" tag.
      def self.last_instructions(user_id, address_id)
        link = Ecommerce::PayLink.where(user_id: user_id, address_id: address_id)
          .where.not(delivery_comments: [nil, ""]).where.not(order_id: nil).order(created_at: :desc).first
        order = Ecommerce::Order.where(user_id: user_id, shipping_address_id: address_id)
          .where.not(platform: "whatsapp").where.not(delivery_comments: [nil, ""]).order(created_at: :desc).first
        latest = [link, order].compact.max_by(&:created_at)
        latest&.delivery_comments.to_s.strip.presence
      end

      def initialize(user, locale: I18n.locale)
        @user = user
        @locale = locale
      end

      def call
        Globalize.with_locale(@locale) do
          {
            stats: stats,
            last_orders: last_orders,
            purchase_history: purchase_history,
            addresses: addresses,
            invoice_info: invoice_info,
            doc_id: @user.doc_id.presence,
            preferred_receipt: preferred_receipt
          }
        end
      end

      def paid_orders
        @paid_orders ||= @user.orders.where(status: "active", payment_status: "paid")
      end

      def stats
        count = paid_orders.count
        return { orders_count: 0 } if count.zero?
        first, last = paid_orders.minimum(:created_at), paid_orders.maximum(:created_at)
        average_usd_cents = (paid_orders.sum(:amount_cents) / count.to_f).round
        {
          orders_count: count,
          first_order_date: first.to_date.iso8601,
          last_order_date: last.to_date.iso8601,
          days_since_last_order: (Date.current - last.to_date).to_i,
          average_order: Amounts.display_pen(Amounts.pen_cents(average_usd_cents / 100.0))
        }
      end

      def last_orders
        paid_orders.order(created_at: :desc).limit(RECENT_ORDERS).includes(order_items: :product).map do |o|
          {
            number: o.id.to_s,
            date: o.created_at.to_date.iso8601,
            days_ago: (Date.current - o.created_at.to_date).to_i,
            platform: o.platform,
            items: o.order_items.first(8).map { |i| { product_id: i.product_id, name: i.product&.name, quantity: i.quantity } }
          }
        end
      end

      # One row per product ever bought, most often bought first.
      def purchase_history
        rows = Ecommerce::OrderItem.joins(:order).merge(paid_orders.unscope(:order))
          .where(ecommerce_order_items: { status: "active" })
          .group(:product_id)
          .order(Arel.sql("COUNT(DISTINCT ecommerce_orders.id) DESC, MAX(ecommerce_orders.created_at) DESC"))
          .limit(HISTORY_LIMIT)
          .pluck(:product_id, Arel.sql("COUNT(DISTINCT ecommerce_orders.id)"), Arel.sql("SUM(ecommerce_order_items.quantity)"),
                 Arel.sql("MAX(ecommerce_orders.created_at)"))
        products = Ecommerce::Product.where(id: rows.map(&:first)).index_by(&:id)
        rows.filter_map do |product_id, times, quantity, last_at|
          product = products[product_id]
          next unless product
          {
            product_id: product_id,
            name: product.name,
            category: Array(product.category_list).first,
            times_ordered: times.to_i,
            total_quantity: quantity.to_i,
            last_ordered: last_at.to_date.iso8601,
            available: product.status.to_s == "active" && (!product.stockable || product.total_quantity.to_i > 0)
          }
        end
      end

      def addresses
        Ecommerce::Address.where(user_id: @user.id).order(id: :desc).limit(ADDRESS_LIMIT).map { |a| self.class.address_payload(a) }
      end

      def self.address_payload(a)
        { id: a.id, label: a.friendly_street_select, street: a.street, street2: a.street2, district: a.district,
          latitude: a.latitude&.to_f, longitude: a.longitude&.to_f,
          last_instructions: last_instructions(a.user_id, a.id) }
      end

      def invoice_info
        biz = Ecommerce::DataBizInvoice.find_by(user_id: @user.id)
        biz&.vat.present? ? { ruc: biz.vat, razon_social: biz.razon_social, address: biz.address } : nil
      end

      def preferred_receipt
        kinds = paid_orders.order(created_at: :desc).limit(10).pluck(:efact_type)
        return nil if kinds.empty?
        kinds.tally.max_by { |_, n| n }.first.to_s
      end
    end
  end
end
