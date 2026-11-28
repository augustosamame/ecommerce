module Ecommerce
  # The WhatsApp shopper's payment page: /store/pay/:token.
  #
  # One mobile page, no login, nothing to fill in: the order, delivery and
  # receipt type were settled in the chat. The token alone authorizes paying
  # this one quote. Deliberately not an Ecommerce::ApplicationController
  # subclass: none of the storefront's cart/session/wishlist filters apply.
  class PayLinksController < ActionController::Base
    protect_from_forgery with: :exception
    layout false

    before_action :set_link
    before_action :set_context

    # GET /store/pay/:token
    def show
      response.headers["Cache-Control"] = "no-store"
      response.headers["X-Robots-Tag"] = "noindex"
      @quote = @link&.quote_data
      @address = @link && Ecommerce::Address.find_by(id: @link.address_id)
      @state =
        if @link.nil? then :not_found
        elsif @link.paid? then :paid
        elsif @link.awaiting_cash? then :awaiting_cash
        elsif @link.void? then :changed
        elsif !@link.payable? then :expired
        else :open
        end
      render "ecommerce/pay_links/show"
    end

    # POST /store/pay/:token/prepare { method: card|yape }
    def prepare
      return gone unless @link&.payable?
      result = processor.prepare(params[:method])
      return render_result(result) unless result.status == :ready
      render json: { status: "ready", culqi_order_id: result.cip&.dig(:culqi_order_id), amount: @link.amount_pen_cents }
    end

    # POST /store/pay/:token/charge { method: card|yape, token, device_fingerprint, authentication_3ds }
    def charge
      return gone unless @link&.payable?
      result =
        if params[:method] == "yape"
          processor.charge_yape(token: token_param, device_fingerprint: params[:device_fingerprint])
        else
          processor.charge_card(token: token_param, device_fingerprint: params[:device_fingerprint],
                                authentication_3ds: params[:authentication_3ds].respond_to?(:to_unsafe_h) ? params[:authentication_3ds].to_unsafe_h : params[:authentication_3ds])
        end
      render_result(result)
    end

    # POST /store/pay/:token/cash — PagoEfectivo code
    def cash
      return gone unless @link&.payable?
      render_result(processor.issue_cip)
    end

    private

    def set_link
      @link = Ecommerce::PayLink.find_by_token(params[:token])
    end

    def set_context
      Current.platform = :whatsapp
      Ecommerce::SessionInfo.current_session_currency = "pen"
      I18n.locale = @link&.locale.presence || :"es-PE"
      @en = I18n.locale.to_s.start_with?("en")
    end

    def processor
      Ecommerce::Shopping::PaymentProcessor.new(@link)
    end

    def token_param
      raw = params[:token_payload]
      raw.respond_to?(:to_unsafe_h) ? raw.to_unsafe_h : raw
    end

    def gone
      render json: { status: "unavailable", message: @en ? "This link is no longer available." : "Este enlace ya no está disponible." }, status: :gone
    end

    def render_result(result)
      payload = { status: result.status.to_s, message: result.message }
      payload[:order_number] = result.order&.id
      payload[:cip] = result.cip&.slice(:code, :expires_at) if result.status == :pending_cash
      render json: payload, status: (result.ok? || result.status == :three_ds_required ? :ok : :unprocessable_entity)
    end
  end
end
