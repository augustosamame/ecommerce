require "ostruct"

module Ecommerce
  module Shopping
    # Charges a pay link through the existing Culqi integration:
    #   - card: Culqi token → Ecommerce::Card → Payment#new_culqi_payment (3DS aware)
    #   - Yape: Culqi Yape token → Payment#new_culqi_payment
    #   - PagoEfectivo: Culqi order + confirm → CIP → pending Payment, paid later
    #     by the existing /store/culqi_webhook
    # The amount always comes from the pay link (PEN cents of the frozen quote,
    # re-validated by OrderBuilder), never from the browser.
    class PaymentProcessor
      Result = Struct.new(:status, :message, :order, :cip, keyword_init: true) do
        def ok?
          %i[paid pending_cash].include?(status)
        end
      end

      def initialize(pay_link)
        @link = pay_link
        @user = pay_link.user
      end

      def charge_card(token:, device_fingerprint: nil, authentication_3ds: nil)
        with_order do |order|
          culqi_data = fetch_token(token)
          return failed(t("No pudimos leer la tarjeta. Inténtalo de nuevo.", "We couldn't read the card. Please try again.")) unless culqi_data
          card = Ecommerce::Card.new.create_new_from_culqi(@user, culqi_data)
          return failed(t("No pudimos registrar la tarjeta.", "We couldn't register the card.")) unless card
          charge(order, card, device_fingerprint, authentication_3ds)
        end
      end

      def charge_yape(token:, device_fingerprint: nil)
        with_order do |order|
          token_id = token.is_a?(String) && !token.strip.start_with?("{") ? token : fetch_token(token)&.dig(:id)
          return failed(t("No pudimos leer el pago con Yape.", "We couldn't read the Yape payment.")) if token_id.blank?
          source = OpenStruct.new(processor_token: token_id.to_s, payment_email: @user.email.to_s)
          charge(order, source, device_fingerprint, nil)
        end
      end

      # Validates the quote (creating the Order) and, for Yape, creates the
      # Culqi order the v4 checkout needs. => Result(status: :ready, ...)
      def prepare(method)
        with_order do |order|
          culqi_order_id = nil
          if method.to_s == "yape"
            created = create_culqi_order(order, confirm: false)
            return failed(created[:error]) if created[:error]
            culqi_order_id = created[:culqi_order_id]
          end
          Result.new(status: :ready, order: order, cip: { culqi_order_id: culqi_order_id })
        end
      end

      def issue_cip
        with_order do |order|
          cip = create_culqi_cip(order)
          return failed(cip[:error]) if cip[:error]
          Ecommerce::Payment.new.new_pagoefectrivo_payment(@user, cip[:culqi_order_id], @link.amount_pen_cents, "PEN", "Order", order.id, SecureRandom.uuid)
          order.update!(pagoefectivo_cip: cip[:code], pagoefectivo_exp_date: cip[:expires_at], pagoefectivo_qr_code: cip[:qr])
          @link.update!(status: :awaiting_cash)
          close_cart!
          Events.emit("payment.cip_created", pay_link: @link, order: order, data: { cip: cip[:code], expires_at: cip[:expires_at] })
          Result.new(status: :pending_cash, order: order, cip: cip)
        end
      end

      private

      def with_order
        return failed(t("Este enlace ya no está disponible.", "This link is no longer available.")) unless @link.payable?
        Current.platform = :whatsapp
        order = OrderBuilder.call(@link)
        yield order
      rescue OrderBuilder::QuoteChanged
        @link.void!
        Events.emit("pay_link.changed", pay_link: @link)
        Result.new(status: :quote_changed, message: t("Algo cambió en tu pedido (precio o stock). Vuelve al chat y te enviamos el total actualizado.",
                                                      "Something in your order changed (price or stock). Go back to the chat and we'll send you the updated total."))
      end

      def charge(order, source, device_fingerprint, authentication_3ds)
        ok, message = Ecommerce::Payment.new.new_culqi_payment(
          @user, source, @link.amount_pen_cents, "PEN", "Order", order.id, SecureRandom.uuid, device_fingerprint, authentication_3ds
        )
        if ok
          finalize!
          Result.new(status: :paid, order: order.reload)
        elsif message == "3DS_FLOW_REQUIRED"
          Result.new(status: :three_ds_required, order: order)
        else
          failed(message.presence || t("El pago fue rechazado.", "The payment was declined."), order)
        end
      end

      def finalize!
        @link.update!(status: :paid, paid_at: Time.current) unless @link.paid?
        close_cart!
      end

      def close_cart!
        @link.cart.update!(status: "closed") if @link.cart.active?
      end

      def failed(message, order = nil)
        Result.new(status: :failed, message: message, order: order)
      end

      # The pay page posts the Culqi token object (as the web checkout does);
      # a bare token id is looked up with Culqi::Token.get.
      def fetch_token(token)
        token = JSON.parse(token) if token.is_a?(String) && token.strip.start_with?("{")
        token = token.to_unsafe_h if token.respond_to?(:to_unsafe_h)
        return token.deep_symbolize_keys if token.is_a?(Hash) && (token[:id] || token["id"]).present?
        body, _status = Culqi::Token.get(token.to_s.strip)
        parsed = JSON.parse(body.to_s, symbolize_names: true)
        parsed.is_a?(Hash) && parsed[:id].present? ? parsed : nil
      rescue StandardError => e
        Rails.logger.error("[Shopping] Culqi token fetch failed: #{e.class}: #{e.message}")
        nil
      end

      # Same calls as Api::V1::CheckoutController#create_culqi_order: create
      # the Culqi order with the secret key, confirm it with the public key to
      # get the CIP.
      def create_culqi_cip(order)
        public_key = Ecommerce::PaymentMethod.find_by(name: "Card", processor: "Culqi")&.key
        return { error: t("PagoEfectivo no está disponible ahora.", "PagoEfectivo is not available right now.") } if public_key.blank?

        created = create_culqi_order(order, confirm: false)
        return created if created[:error]
        culqi_order_id = created[:culqi_order_id]

        confirmed = culqi_post("https://api.culqi.com/v2/orders/confirm", public_key, { order_id: culqi_order_id })
        body = confirmed[:body]
        return { error: culqi_error(body) } unless confirmed[:ok] && body.is_a?(Hash) && body["payment_code"].present?

        expires = body["expiration_date"].presence && Time.zone.at(body["expiration_date"].to_i).in_time_zone("Lima")
        { culqi_order_id: culqi_order_id, code: body["payment_code"], qr: body["qr"], expires_at: expires&.strftime("%Y-%m-%d %H:%M") }
      rescue StandardError => e
        Rails.logger.error("[Shopping] Culqi CIP failed: #{e.class}: #{e.message}")
        { error: t("No pudimos generar el código de PagoEfectivo.", "We couldn't create the PagoEfectivo code.") }
      end

      def create_culqi_order(order, confirm:)
        phone = @user.username.to_s.split(":").first.to_s.gsub(/\D/, "")
        created = culqi_post("https://api.culqi.com/v2/orders", Culqi.secret_key, {
          title: I18n.t("ecommerce.processor.culqi.payment_popup_title", site_name: Ecommerce.site_name, default: Ecommerce.site_name.to_s),
          amount: @link.amount_pen_cents,
          currency_code: "PEN",
          description: "Order # #{order.id}",
          order_number: "#{order.id}-#{SecureRandom.random_number(10_000)}",
          expiration_date: (Time.current + 24.hours).to_i,
          confirm: confirm,
          client_details: { first_name: @user.first_name.to_s, last_name: @user.last_name.to_s, email: @user.email.to_s, phone_number: phone }
        })
        culqi_order_id = created[:body].is_a?(Hash) && created[:body]["id"]
        return { error: culqi_error(created[:body]) } unless created[:ok] && culqi_order_id
        { culqi_order_id: culqi_order_id }
      rescue StandardError => e
        Rails.logger.error("[Shopping] Culqi order failed: #{e.class}: #{e.message}")
        { error: t("No pudimos iniciar el pago.", "We couldn't start the payment.") }
      end

      def culqi_post(url, key, body)
        response = HTTParty.post(url, body: body.to_json, timeout: 20,
                                 headers: { "Content-Type" => "application/json", "Accept" => "application/json", "Authorization" => "Bearer #{key}" })
        parsed = JSON.parse(response.body.to_s) rescue { "error" => response.body.to_s }
        { ok: response.success?, body: parsed }
      end

      def culqi_error(body)
        body.is_a?(Hash) ? (body["user_message"] || body["merchant_message"]).presence || t("Error con PagoEfectivo.", "PagoEfectivo error.") : t("Error con PagoEfectivo.", "PagoEfectivo error.")
      end

      def t(es, en)
        @link.locale.to_s.start_with?("en") ? en : es
      end
    end
  end
end
