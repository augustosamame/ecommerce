require_dependency "ecommerce/application_controller"

module Ecommerce
  class CheckoutController < ApplicationController
    # Guest checkout: allow logged-out visitors to view checkout and submit the
    # disguised "Comprar como Invitado" form without hitting the global
    # authenticate_user! wall (defined in the host ApplicationController).
    skip_before_action :authenticate_user!, only: [:show, :pre_checkout, :guest_register, :check_stock_cart_js_from_checkout]
    #before_action :set_checkout, only: [:show, :edit, :update, :destroy]
    before_action :find_or_create_order, only: [:pay_order_culqi_checkout, :pay_order_pagoefectivo_checkout, :pay_order_bank, :pay_order_manual]
    before_action :consolidate_cart, only: [:show]
    before_action :check_stock_cart, only: [:show]

    def consolidate_cart
      already_added = Array.new
      @cart.cart_items.each do |cart_item|
        unless already_added.include? cart_item.id
          found_same_product = @cart.cart_items.where(product_id: cart_item.product_id).where.not(id: cart_item.id).first
          if found_same_product
            new_quantity = found_same_product.quantity + cart_item.quantity
            cart_item.update(quantity: new_quantity)
            found_same_product.update(quantity: 0)
            already_added << found_same_product.id
          end
        end
      end
      # destroy all zero rows
      non_cached_cart = Ecommerce::Cart.find(@cart.id)
      non_cached_cart.cart_items.each do |cart_item|
        cart_item.destroy if cart_item.quantity < 1
      end
      set_cart
    end

    def check_stock_cart
      @not_in_stock_array = Array.new
      @not_in_stock_alert_en = ''
      @not_in_stock_alert_es = ''
      @cart.cart_items.each do |cart_item|
        if cart_item.product.inactive? || (cart_item.quantity > cart_item.product.total_quantity)
          adjusted_quantity = cart_item.product.inactive? ? 0 : cart_item.product.total_quantity
          @not_in_stock_array << { inactive: cart_item.product.inactive?, new_quantity: adjusted_quantity }
          if cart_item.product.inactive? || cart_item.product.total_quantity == 0
            @not_in_stock_alert_en += "#{cart_item.product.name} is no longer available. If has been removed from your cart. "
            @not_in_stock_alert_es += "#{cart_item.product.name} ya no se encuentra disponible. Lo hemos eliminado de su carrito de compras. "
            cart_item.destroy
          else
            @not_in_stock_alert_en += "#{cart_item.product.name} only has Qty: #{cart_item.product.total_quantity} available. We have adjusted the quantity in your cart. "
            @not_in_stock_alert_es += "#{cart_item.product.name} solo tiene Cant: #{cart_item.product.total_quantity} disponible. Hemos ajustado la cantidad en su carrito. "
            cart_item.update(quantity: adjusted_quantity)
          end
        end
      end

      set_cart #in order to refresh cart after modifying cart_items

    end

    def check_stock_cart_js_from_checkout
      not_in_stock = false
      @cart.cart_items.each do |cart_item|
        if cart_item.product.inactive? || (cart_item.quantity > cart_item.product.total_quantity)
          not_in_stock = true
        end
      end
      respond_to do |format|
        format.json {
          render json: { in_stock: !not_in_stock }.to_json and return
        }
      end
    end

    def save_factura_info
      data_biz = Ecommerce::DataBizInvoice.find_or_create_by(user_id: current_user.id)
      if data_biz.update(
        vat: params[:vat].to_s.strip,
        razon_social: params[:razon_social].to_s.strip,
        address: params[:address].to_s.strip,
        city: params[:city].to_s.strip
      )
        render json: {
          success: true,
          vat: data_biz.vat,
          razon_social: data_biz.razon_social,
          address: data_biz.address,
          city: data_biz.city
        }
      else
        render json: { success: false, errors: data_biz.errors.full_messages }, status: :unprocessable_entity
      end
    end

    # Guest checkout: the disguised "Comprar como Invitado" form posts here.
    # We find-or-create a (guest) user from the captured data, silently sign
    # them in (so the rest of checkout runs exactly as a logged-in user), move
    # the session cart onto the user, and create their shipping address.
    #
    # Returns JSON shaped like AddressesController#create so the existing
    # checkout JS can drop the new address into the (hidden) #address_id select
    # and continue to payment. We also return a fresh CSRF token because Devise
    # rotates it on sign-in, which would otherwise 422 the follow-up payment
    # POSTs that reuse the page's now-stale token.
    def guest_register
      user = User.find_or_create_guest_for_checkout(
        first_name: params[:first_name],
        last_name:  params[:last_name],
        username:   params[:username],
        email:      params[:email]
      )

      unless user&.persisted?
        errors = user ? user.errors.full_messages : [t('.you_must_pick_or_save_an_address', default: 'Invalid data')]
        render json: { success: false, errors: errors }, status: :unprocessable_entity and return
      end

      # Guest asked for a factura: validate its RUC data BEFORE signing in,
      # so a bad RUC leaves the visitor a guest and the page can say so.
      factura = %w[factura_vat factura_razon_social factura_address factura_city]
                  .to_h { |k| [k, params[k].to_s.strip] }
      if factura.values.any?(&:present?)
        unless factura.values.all?(&:present?) && factura["factura_vat"].match?(/\A\d{11}\z/)
          render json: { success: false, errors: [t('ecommerce.globalcanasta.checkout.show.you_must_enter_factura_info', default: 'Complete los datos de factura (RUC de 11 dígitos)')] },
                 status: :unprocessable_entity and return
        end
      end

      sign_in(user)

      # Saved where a signed-in checkout keeps it (the order's factura is
      # built from the user's DataBizInvoice).
      if factura.values.any?(&:present?)
        Ecommerce::DataBizInvoice.find_or_create_by(user_id: user.id).update(
          vat: factura["factura_vat"], razon_social: factura["factura_razon_social"],
          address: factura["factura_address"], city: factura["factura_city"]
        )
      end

      # Transfer the anonymous session cart to the now-signed-in user (fills the
      # long-standing TODO in application_controller#set_cart).
      if @cart && @cart.user_id.blank?
        @cart.update(user_id: user.id)
        user.update(last_cart: @cart.id)
      end

      address = Address.new(
        name: params[:address_name].presence || 'Home',
        street: params[:street],
        district: params[:district],
        city: 'Lima',
        state: 'Lima',
        country: 'Peru',
        shipping_or_billing: 'shipping',
        latitude: params[:latitude],
        longitude: params[:longitude],
        raw_address: params[:raw_address]
      )
      address.user = user

      if address.district.present? && !address.district.starts_with?("Lima")
        district_part = address.district.split("-")[0]
        address.city = district_part&.strip
        address.state = district_part&.strip
      end

      if address.save
        render json: {
          success: true,
          signed_in: true,
          csrf_token: form_authenticity_token,
          address: { id: address.id, display: "#{address.name}, #{address.street}, #{address.district}" },
          client_details: {
            first_name: user.first_name,
            last_name: user.last_name,
            email: user.email,
            phone: "+51#{user.username}".split(':')[0].gsub(/[^\d]/, '')
          }
        }, status: :created
      else
        render json: { success: false, errors: address.errors.full_messages }, status: :unprocessable_entity
      end
    end

    def pre_checkout
      session[:pre_checkout_shown_cart] = @cart.id
      children = Ecommerce::Product.active.where(cross_sell_default: true).pluck(:id).uniq
      @cart.cart_items.includes(:product).each do |cart_item|
        children += [cart_item.product.id] unless cart_item.product.cross_sell_products.blank?
      end
      @products = Ecommerce::Product.where(id: children.uniq).page(params[:page])
      #render "ecommerce/#{Ecommerce.ecommerce_layout}/product/index" and return
      render "ecommerce/#{Ecommerce.ecommerce_layout}/checkout/pre_checkout" and return
    end

    # GET /checkout
    def show
      unless @cart.cart_items.blank?
        #session[:pre_checkout_shown_cart] = nil #remove to show pre_checkout only once per cart
        unless @cart.id == session[:pre_checkout_shown_cart] #show pre_checkout only once per cart
          #check if cross_selling setting is true AND (default_cross_sell OR cross_sell products in cart exist)
          if Ecommerce::Control.find_by(name: 'cross_selling_pre_checkout_active').try(:boolean_value)
            if Ecommerce::Product.active.find_by(cross_sell_default: true).blank?
              found_cross_sell = false
              @cart.cart_items.includes(:product).each do |cart_item|
                found_cross_sell = true unless cart_item.product.cross_sell_products.blank?
              end
              redirect_to pre_checkout_path and return if found_cross_sell
            else
              redirect_to pre_checkout_path and return
            end
          end
        end
      end

      @guest_checkout = current_user.nil?
      if current_user
        @address = Address.new(user_id: current_user.id)
        @picked_address = Address.new(user_id: current_user.id)
        @checkout_addresses = Address.where(user_id: current_user.id).order(id: :asc)
      else
        # Guest: no saved addresses; the disguised guest form supplies the data.
        @address = Address.new
        @picked_address = Address.new
        @checkout_addresses = []
      end
      #@districts = ['San Isidro', 'Miraflores', 'Barranco', 'Santiago de Surco', 'La Molina','Chorrillos','San Borja','San Luis','Surquillo','San Miguel','Pueblo Libre','La Victoria','Magdalena','Jesus María','Lince', 'Bellavista de Callao', 'La Perla', 'Breña', 'San Martin de Porras', 'Los Olivos', 'San Juan de Miraflores'].sort
      @districts = Province.all.order(priority: :asc).map{|p| "#{p.province} - #{p.district}"}
      @cart_subtotal = 0
      @cart.cart_items.includes(:product).each do |cart_item|
        @cart_subtotal += cart_item.line_total(current_user)
      end
      @cart_subtotal_after_discount = @cart_subtotal
      if @combo_total_discount_usd && @combo_total_discount_usd > 0
        money_object_discount = Money.new(@combo_total_discount_usd * 100, 'PEN')
        @cart_subtotal_after_discount = @cart_subtotal - money_object_discount
      end
      #active payment methods in view
      @payment_bank_deposit = PaymentMethod.is_active.find_by(name: "Bank Deposit")
      @payment_manual = PaymentMethod.is_active.find_by(name: "Manual")
      @payment_credit_card_visanet = PaymentMethod.is_active.find_by(name: "Card", processor: "Visanet")
      @payment_credit_card_culqi = PaymentMethod.is_active.find_by(name: "Card", processor: "Culqi")
      @current_doc_id = current_user.try(:doc_id)
      @dni_required = (@cart_subtotal.to_f >= 0)
      #@dni_required = (@cart_subtotal.to_f >= 10)

      @current_user_first_name = current_user.try(:first_name)
      @current_user_last_name = current_user.try(:last_name)
      @current_user_email = current_user.try(:email)
      @current_user_phone = current_user ? "+51#{current_user.username}".split(':')[0].gsub(/[^\d]/, '') : ""

      @coupons_active = Ecommerce::allow_coupons
      @always_on_coupon_redeemable = @always_on_coupon && @always_on_coupon.validate_redemption(user: current_user, platform: 'web').first

      # Saved factura (invoice) data is session-dependent; hidden for guests.
      @info_factura_available = false
      if current_user
        info_factura_vat = !Ecommerce::DataBizInvoice.find_by(user_id: current_user.id).try(:vat).blank?
        if info_factura_vat
          @info_factura = Ecommerce::DataBizInvoice.find_by(user_id: current_user.id)
          @info_factura_available = true
          @factura_vat = @info_factura.vat
          @factura_razon_social = @info_factura.razon_social
          @factura_address = @info_factura.address
          @factura_city = @info_factura.city
        end
      end

      FacebookConversionsWorker.perform_async('ViewContent', {
        email: current_user.try(:email) || "guest@expatshop.pe",
        user_id: current_user.try(:id) || "guest",
        event_source_url: "https://expatshop.pe/store/checkout/show"
      }) if Rails.env == "production"
      render "ecommerce/#{Ecommerce.ecommerce_layout}/checkout/show"
    end

    def find_or_create_order
      if params[:cart_id]
        cart_still_active = Cart.find_by(id: params[:cart_id].to_i)
        unless cart_still_active
          flash[:error] = t('.error_cart_already_placed')
          flash.keep(:error)
          render(js: "window.location = '#{orders_path}'") and return
        end

        # Reject empty-cart submissions before any Order is created. The form
        # may have been rendered while items existed but the cart was emptied
        # (cleanup, manual remove, race with a different tab) before the user
        # hit Submit. Without this guard we used to create an order with only
        # shipping cost and zero line items, which then crashed the Interakt
        # callback (`array_of_hashes.first.keys` on nil).
        unless cart_still_active.cart_items.exists?
          flash[:error] = t('.error_cart_already_placed')
          flash.keep(:error)
          render(js: "window.location = '#{cart_path}'") and return
        end
      end
      order_with_cart_exists = Order.find_by(cart_id: params[:cart_id].to_i)
      @order = order_with_cart_exists
      unless @order
        if params[:order_id]
          @order = Order.find(params[:order_id])
        else
          posted_address = params[:picked_shipping_address_id]
          last_user_address = Address.where(user_id: current_user.id).order(:id).last

          # Determine shipping address ID - use posted address, fallback to last user address
          if posted_address.present?
            shipping_address_id = posted_address.to_i
          elsif last_user_address.present?
            shipping_address_id = last_user_address.id
          else
            # No address available - redirect back with error
            flash[:error] = t('.you_must_pick_or_save_an_address')
            flash.keep(:error)
            render js: "window.location = '#{checkout_path}'" and return
          end

          used_coupon = Coupon.find_by(coupon_code: params[:applied_coupon])
          if used_coupon && !used_coupon.enabled_for_platform?('web')
            used_coupon = nil
          end
          points_redeemed_amount = params[:points_redeemed_amount].to_i
          ActiveRecord::Base.transaction do
            @order = Order.new( user_id: current_user.id,
                          amount: Money.new((params[:amount].to_i + points_redeemed_amount), 'usd'),
                          shipping_amount: Money.new((params[:shipping_amount].to_i), 'usd'),
                          stage: "stage_new",
                          cart_id: params[:cart_id].to_i,
                          shipping_address_id: shipping_address_id,
                          billing_address_id: shipping_address_id,
                          payment_status: "unpaid",
                          efact_type: params[:want_factura] == "true" ? "factura" : "boleta",
                          required_doc: params[:required_doc],
                          delivery_comments: params[:delivery_instructions].try(:strip),
                          coupon_id: used_coupon.try(:id),
                          discount_amount: Money.new((params[:discount_amount].to_i), 'usd'),
                          points_redeemed_amount: points_redeemed_amount,
                          status: "active",
                          process_comments: params[:pagoefectivo_payment_code].blank? ? "" : "Pagoefectivo CIP #{params[:pagoefectivo_payment_code]}",
                          pagoefectivo_cip: params[:pagoefectivo_payment_code],
                          pagoefectivo_exp_date: params[:pagoefectivo_exp_date],
                          pagoefectivo_qr_code: params[:pagoefectivo_qr_code]
                          )
            if used_coupon
              current_uses = used_coupon.current_uses || 0
              used_coupon.update(current_uses: current_uses + 1)
            end
            if @order.save
              ActiveRecord::Base.transaction do
                current_user.update(doc_id: @order.required_doc) unless @order.required_doc.blank?
                unless @order.points_redeemed_amount.blank?
                  current_user.update(points: (current_user.points - @order.points_redeemed_amount))
                  PointsTransaction.create(user_id: current_user.id, points: -@order.points_redeemed_amount, tx_type: 'redemption', tx_id: @order.id)
                end
                @cart_items = CartItem.where(cart_id: params[:cart_id].to_i)
                @cart_items.each do |item|
                  OrderItem.create!(
                    order_id: @order.id,
                    product_id: item.product_id,
                    price: item.unit_price(current_user),
                    quantity: item.quantity,
                    status: "active",
                    pre_checkout: item.pre_checkout
                  )
                end
                close_cart_and_create_new
              end
            end
          end
        end
      end
    end

    def close_cart_and_create_new
      @cart.update(status: "closed")
      @cart = Cart.create(user_id: current_user.id, status: "active", abandoned_email_sent: false)
      session[:cart_id] = @cart.id
    end

    def pay_order_culqi_checkout
      Rails.logger.debug "Incoming params: #{params.inspect}"
      #Rails.logger.debug params
      points_payment_method = PaymentMethod.find_by(name: "Points")
      Rails.logger.debug "Points payment method: #{points_payment_method.inspect}"
      card_token_created = Card.new.create_new_from_culqi(current_user, params[:culqi_token])
      Rails.logger.debug "Card token created: #{card_token_created.inspect}"
      if card_token_created

        unless params[:points_redeemed_amount].blank?
          unless params[:points_redeemed_amount].to_i == 0
            Rails.logger.debug "Points redeemed amount: #{params[:points_redeemed_amount]}"
            #points payment
            Payment.create(
              user_id: current_user.id,
              order_id: @order.id,
              payment_method_id: points_payment_method.id,
              payment_request_id: params[:payment_request_id],
              amount_cents: params[:points_redeemed_amount],
              currency: "usd", # points are USD-denominated (they offset the USD order total)
              date: Time.now, status: "active"
            )
          end
        end

        #card payment
        payment_created = Payment.new.new_culqi_payment(
          current_user,
          card_token_created,
          params[:culqi_payment_amount],
          params[:currency],
          "Order",
          @order.id,
          params[:payment_request_id],
          params[:device_finger_print_id]
        )
        Rails.logger.debug "Card payment created: #{payment_created.inspect}"
      end
      if payment_created[0]
        flash[:notice] = t('.your_order_was_successfully_placed')
        Rails.logger.debug "Payment successful"
        Rails.logger.info payment_created[0]
        flash.keep(:notice)
        render js: "window.location = '#{root_path}'"
        #redirect_to root_path, notice: 'Pago exitoso'
      else
        if payment_created[1] == "3DS_FLOW_REQUIRED"
          Rails.logger.info("3DS_FLOW_REQUIRED")
          render json: { result: "3ds_required" } and return
        end


        flash[:error] = payment_created[1] || t('.error_when_processing_payment')
        Rollbar.error(payment_created[1])
        Rails.logger.error payment_created[1]
        flash.keep(:error)
        render js: "window.location = '#{order_path(@order.id, :error => t('.error_when_processing_payment'))}'"
        #redirect_to "ecommerce/#{Ecommerce.ecommerce_layout}/checkout/show", error: 'Error al realizar el Pago'
      end
    end

    def pay_order_culqi_checkout_3ds_step
      Rails.logger.debug "Incoming params: #{params.inspect}"
      card_token_created = Card.new.create_new_from_culqi(current_user, params[:culqi_token])
      Rails.logger.debug "Card token created: #{card_token_created.inspect}"
      if card_token_created
        if params[:order_id].present?
          @order = Order.find(params[:order_id])
        else
          @order = Ecommerce::Order.where(cart_id: params[:cart_id]).last
        end
        Rails.logger.debug "Order found: #{@order.inspect}"
        #card payment
        payment_created = Payment.new.new_culqi_payment(
          current_user,
          card_token_created,
          params[:culqi_payment_amount],
          params[:currency],
          "Order",
          @order.id,
          params[:payment_request_id],
          params[:device_finger_print_id],
          params[:authentication_3DS]
        )
        Rails.logger.debug "Payment created: #{payment_created.inspect}"
      end
      

      if payment_created[0]
        flash[:notice] = t('.your_order_was_successfully_placed')
        Rails.logger.info payment_created[0]
        flash.keep(:notice)
        render js: "window.location = '#{root_path}'"

        Rails.logger.debug "Payment created: #{payment_created.inspect}"
        #redirect_to root_path, notice: 'Pago exitoso'
      else
        flash[:error] = payment_created[1] || t('.error_when_processing_payment')
        Rollbar.error(payment_created[1])
        Rails.logger.error payment_created[1]
        flash.keep(:error)
        render js: "window.location = '#{order_path(@order.id, :error => t('.error_when_processing_payment'))}'"
        #redirect_to "ecommerce/#{Ecommerce.ecommerce_layout}/checkout/show", error: 'Error al realizar el Pago'
        Rails.logger.debug "Error: #{payment_created[1]}"
      end
    end

    def pay_order_pagoefectivo_checkout
      #byebug
      #Rails.logger.debug params
      points_payment_method = PaymentMethod.find_by(name: "Points")

      unless params[:points_redeemed_amount].blank?
        unless params[:points_redeemed_amount].to_i == 0

          #points payment
          Payment.create(
            user_id: current_user.id,
            order_id: @order.id,
            payment_method_id: points_payment_method.id,
            payment_request_id: params[:payment_request_id],
            amount_cents: params[:points_redeemed_amount],
            currency: "usd", # points are USD-denominated (they offset the USD order total)
            date: Time.now, status: "active"
          )
        end
      end

      payment_created = Payment.new.new_pagoefectrivo_payment(current_user, params[:culqi_order_id], params[:culqi_payment_amount], params[:currency], "Order", @order.id, params[:payment_request_id])
      flash[:notice] = t('.your_order_was_successfully_placed_pagoefectivo', pagoefectivo_cip: params[:pagoefectivo_payment_code])
      flash.keep(:notice)
      render js: "window.location = '#{order_path(@order.id, :notice => t('.your_order_was_successfully_placed'))}'"
    end

    def pay_order_bank
      #Rails.logger.debug params
      points_payment_method = PaymentMethod.find_by(name: "Points")

      unless params[:points_redeemed_amount].blank?
        unless params[:points_redeemed_amount].to_i == 0

          #points payment
          Payment.create(
            user_id: current_user.id,
            order_id: @order.id,
            payment_method_id: points_payment_method.id,
            payment_request_id: params[:payment_request_id],
            amount_cents: params[:points_redeemed_amount],
            currency: "usd", # points are USD-denominated (they offset the USD order total)
            date: Time.now, status: "active"
          )
        end
      end

      flash[:notice] = t('.your_order_was_successfully_placed')
      flash.keep(:notice)
      render js: "window.location = '#{order_path(@order.id)}'"
    end

    def pay_order_manual
      #Rails.logger.debug params
      points_payment_method = PaymentMethod.find_by(name: "Points")

      unless params[:points_redeemed_amount].blank?
        unless params[:points_redeemed_amount].to_i == 0

          #points payment
          Payment.create(
            user_id: current_user.id,
            order_id: @order.id,
            payment_method_id: points_payment_method.id,
            payment_request_id: params[:payment_request_id],
            amount_cents: params[:points_redeemed_amount],
            currency: "usd", # points are USD-denominated (they offset the USD order total)
            date: Time.now, status: "active"
          )
        end
      end

      flash[:notice] = t('.your_order_was_successfully_placed')
      flash.keep(:notice)
      render js: "window.location = '#{order_path(@order.id)}'"
    end

    private

      # Only allow a trusted parameter "white list" through.
      def cart_params
        params.require(:checkout).permit(:user_id)
      end
  end
end
