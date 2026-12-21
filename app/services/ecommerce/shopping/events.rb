module Ecommerce
  module Shopping
    # Events for the CRM's WhatsApp shopper, delivered by ShoppingEventWorker
    # as a signed POST (X-Shopping-Signature: hex HMAC-SHA256 of the body with
    # SHOPPING_WEBHOOK_SECRET) to the shopping_crm_webhook_url Control.
    #
    # Only WhatsApp orders / pay links produce events. Types:
    #   order.paid, invoice.ready, order.shipped, order.delivered,
    #   payment.cip_created, pay_link.expired, pay_link.changed, pay_link.voided,
    #   restock.due (sent to opted-in customers, see RestockNotifier)
    module Events
      module_function

      def enabled?
        Ecommerce::Control.get_control_value("shopping_crm_webhook_url").present? && ENV["SHOPPING_WEBHOOK_SECRET"].present?
      end

      def emit(type, pay_link: nil, order: nil, data: {})
        return unless enabled?
        pay_link ||= order && Ecommerce::PayLink.where(order_id: order.id).order(:id).last
        return unless pay_link || order&.whatsapp?
        payload = build(type, pay_link: pay_link, order: order, data: data)
        ShoppingEventWorker.perform_async(payload.to_json)
      rescue StandardError => e
        Rails.logger.error("[Shopping] event #{type} not queued: #{e.class}: #{e.message}")
      end

      # Restock reminders aren't tied to a pay link: the CRM finds the chat by
      # the customer's number.
      def emit_restock(contact:, user:, reminders:)
        payload = {
          event_id: SecureRandom.uuid,
          type: "restock.due",
          occurred_at: Time.current.iso8601,
          crm_ref: nil,
          customer: { phone: contact.phone, user_id: user.id, first_name: user.first_name },
          data: {
            reminder_ids: reminders.map(&:id),
            items: reminders.map { |r| { product_id: r.product_id, name: r.product.name, quantity: r.quantity } }
          }
        }
        ShoppingEventWorker.perform_async(payload.to_json)
      end

      def build(type, pay_link:, order:, data:)
        pay_link ||= order && Ecommerce::PayLink.where(order_id: order.id).order(:id).last
        order ||= pay_link&.order
        phone = pay_link&.cart&.device_id.to_s.delete_prefix("wa:").presence
        {
          event_id: SecureRandom.uuid,
          type: type,
          occurred_at: Time.current.iso8601,
          crm_ref: pay_link&.crm_ref,
          customer: customer_payload(phone, order&.user_id || pay_link&.user_id),
          pay_link: pay_link && { id: pay_link.id, status: pay_link.status, expires_at: pay_link.expires_at&.iso8601 },
          order: order && order_payload(order),
          data: data
        }
      end

      # restock_opt_in: nil until the customer answers the shopper's question.
      def customer_payload(phone, user_id)
        contact = user_id && Ecommerce::WhatsappContact.find_by(user_id: user_id)
        { phone: phone, user_id: user_id, restock_opt_in: contact&.restock_opt_in }
      end

      def order_payload(order)
        rate = order.exchange_rate.presence&.to_f || Ecommerce::Shopping::Amounts.exchange_rate
        {
          id: order.id,
          number: order.id.to_s,
          stage: order.stage,
          payment_status: order.payment_status,
          total: Ecommerce::Shopping::Amounts.amount(order.amount_cents.to_i / 100.0, rate),
          efact_type: order.efact_type,
          invoice_number: order.efact_number,
          invoice_url: order.efact_invoice_url,
          delivery_date: order.try(:delivery_date)&.iso8601,
          delivery_window: order.try(:delivery_window),
          delivery_window_label: Ecommerce::Shopping::DeliveryOptions.window_label(order.try(:delivery_window)),
          restockable: order.order_items.where(status: "active").joins(:product).where("ecommerce_products.days_to_restock > 0").exists?
        }
      end

      # Customer notices the store used to send through Interakt (web orders
      # and back-in-stock alerts). With the whatsapp_notices_via_crm Control on,
      # the CRM sends them from the shopper's WhatsApp number with approved
      # templates instead. Types: notice.order_placed, notice.order_unpaid,
      # notice.back_in_stock, notice.abandoned_cart.
      def notices_via_crm?
        enabled? && Ecommerce::Control.get_control_value("whatsapp_notices_via_crm").to_s == "true"
      end

      def emit_notice(type, user:, order: nil, data: {})
        phone = user.try(:normalized_phone).to_s
        return if phone.length < 11 || user.try(:interakt_opted_out)

        payload = {
          event_id: SecureRandom.uuid,
          type: type,
          occurred_at: Time.current.iso8601,
          crm_ref: nil,
          customer: { phone: phone, user_id: user.id, first_name: user.try(:first_name), name: user.try(:name) },
          order: order && order_payload(order).merge(shipping_address: order.friendly_shipping_address).merge(notice_lines(order)),
          data: data
        }
        ShoppingEventWorker.perform_async(payload.to_json)
      rescue StandardError => e
        Rails.logger.error("[Shopping] notice #{type} not queued: #{e.class}: #{e.message}")
      end

      # Name, quantity and line price (in soles) of each active item, plus
      # delivery and any discount (points, coupon) so the list adds up to the
      # total, for the order notice.
      def notice_lines(order)
        rate = order.exchange_rate.presence&.to_f || Amounts.exchange_rate
        lines = Globalize.with_locale(:"es-PE") do
          order.order_items.where(status: "active").includes(:product).map do |item|
            # Line prices are USD-magnitude like the order's amount_cents,
            # whatever the currency column says; show them at the order's rate.
            pen = Amounts.pen_cents(item.price_cents.to_i * item.quantity.to_i / 100.0, rate)
            name = item.product&.name.presence || Globalize.with_locale(:"en-PE") { item.product&.name }.to_s
            { name: name, quantity: item.quantity.to_i, total: Amounts.display_pen(pen), pen_cents: pen }
          end
        end
        shipping = Amounts.pen_cents(order.shipping_amount_cents.to_i / 100.0, rate)
        total = Amounts.pen_cents(order.amount_cents.to_i / 100.0, rate)
        discount = lines.sum { |l| l[:pen_cents] } + shipping - total
        { items: lines.map { |l| l.except(:pen_cents) },
          shipping: (Amounts.display_pen(shipping) if shipping.positive?),
          discount: (Amounts.display_pen(discount) if discount > 5) }.compact
      rescue StandardError => e
        Rails.logger.error("[Shopping] notice items: #{e.class}: #{e.message}")
        {}
      end

      def sign(body, secret = ENV["SHOPPING_WEBHOOK_SECRET"])
        OpenSSL::HMAC.hexdigest("SHA256", secret.to_s, body.to_s)
      end
    end
  end
end
