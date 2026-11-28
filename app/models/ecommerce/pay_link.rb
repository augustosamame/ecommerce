module Ecommerce
  # A single-use payment link sent in the WhatsApp chat. It freezes a quote of
  # the cart (CartPricing result) plus the delivery and receipt choices. The
  # pay page charges only if a fresh quote still matches.
  #
  # The raw token is only returned once, from .issue!; the table keeps a
  # SHA-256 digest.
  class PayLink < ApplicationRecord
    self.table_name = "ecommerce_pay_links"

    belongs_to :user
    belongs_to :cart, class_name: "Ecommerce::Cart"
    belongs_to :order, class_name: "Ecommerce::Order", optional: true
    belongs_to :address, class_name: "Ecommerce::Address"

    # awaiting_cash: a PagoEfectivo code was issued; Culqi's webhook pays it.
    enum status: { open: 0, paid: 1, expired: 2, void: 3, awaiting_cash: 4 }
    enum efact_type: { boleta: 0, factura: 1 }, _prefix: :efact

    scope :due_to_expire, -> { open.where("expires_at <= ?", Time.current) }

    def self.digest(raw)
      Digest::SHA256.hexdigest(raw.to_s)
    end

    def self.find_by_token(raw)
      return nil if raw.blank?
      find_by(token_digest: digest(raw))
    end

    def self.ttl
      minutes = Ecommerce::Control.get_control_value("shopping_pay_link_ttl_minutes").to_i
      (minutes > 0 ? minutes : 120).minutes
    end

    # => [pay_link, raw_token]
    def self.issue!(cart:, user:, quote:, address:, efact_type:, required_doc: nil, delivery_date: nil, delivery_window: nil, delivery_comments: nil, crm_ref: nil, locale: I18n.locale)
      raw = SecureRandom.urlsafe_base64(12)
      quote = quote.deep_symbolize_keys
      transaction do
        void_open_for_cart!(cart)
        link = create!(
          token_digest: digest(raw),
          user: user,
          cart: cart,
          address: address,
          quote: quote,
          amount_usd_cents: quote[:total_usd_cents],
          amount_pen_cents: quote.dig(:total, :pen_cents),
          coupon_code: cart.coupon_code,
          efact_type: efact_type.to_s == "factura" ? "factura" : "boleta",
          required_doc: required_doc,
          delivery_date: delivery_date,
          delivery_window: delivery_window,
          delivery_comments: delivery_comments,
          crm_ref: crm_ref,
          locale: locale.to_s.start_with?("en") ? "en-PE" : "es-PE",
          expires_at: Time.current + ttl
        )
        [link, raw]
      end
    end

    # Any change to the cart makes its open links stale. An unpaid order that
    # was created for a link (a declined card) is voided too, which also gives
    # back its coupon use (Order#revert_unpaid_cancellation_credits).
    def self.void_open_for_cart!(cart, except: nil)
      scope = open.where(cart_id: cart.id)
      scope = scope.where.not(id: except.id) if except
      scope.find_each(&:void!)
    end

    def self.pay_url(raw)
      "#{ENV.fetch('SHOPPING_STORE_URL', 'https://expatshop.pe')}/store/pay/#{raw}"
    end

    def payable?
      open? && expires_at > Time.current
    end

    def void!
      transaction do
        update!(status: :void)
        if order&.unpaid? && Ecommerce::Payment.where(order_id: order.id, status: [:active, :pending]).none?
          order.update!(status: "void", stage: "stage_void")
        end
      end
      Ecommerce::Shopping::Events.emit("pay_link.voided", pay_link: self)
    end

    def expire!
      return unless open?
      update!(status: :expired)
      if order&.unpaid? && Ecommerce::Payment.where(order_id: order.id, status: [:active, :pending]).none?
        order.update!(status: "void", stage: "stage_void")
      end
      Ecommerce::Shopping::Events.emit("pay_link.expired", pay_link: self)
    end

    def quote_data
      (quote || {}).deep_symbolize_keys
    end

    def whatsapp_url
      number = Ecommerce::Control.get_control_value("shopping_whatsapp_number").to_s.gsub(/\D/, "")
      number.present? ? "https://wa.me/#{number}" : nil
    end
  end
end
