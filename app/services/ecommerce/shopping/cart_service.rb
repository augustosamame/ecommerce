module Ecommerce
  module Shopping
    # The WhatsApp cart. One active cart per WhatsApp number, owned through
    # device_id "wa:<e164 digits>" and never through user_id, so the website
    # and app (which look carts up by user_id) never see it, and the website
    # cart never shows up in the chat unless the customer imports it.
    #
    # Every change goes through the same model rules as the web: combo bonus
    # rows (Cart#sync_combo_bonus), free-product coupon lines, inactive items.
    # Any change voids open pay links for this cart, since their quote is no
    # longer valid.
    class CartService
      class Error < StandardError; end

      MAX_QUANTITY = 50

      attr_reader :phone, :user

      def initialize(phone:, user: nil, locale: I18n.locale)
        @phone = phone.to_s.gsub(/\D/, "")
        raise Error, "phone required" if @phone.blank?
        @user = user
        @locale = locale
        Current.platform = :whatsapp
      end

      def device_id
        "wa:#{@phone}"
      end

      def cart
        @cart ||= Ecommerce::Cart.where(device_id: device_id, user_id: nil, status: "active").order(:id).last ||
                  Ecommerce::Cart.create!(device_id: device_id, status: "active", abandoned_email_sent: true)
      end

      def pricing(district: nil)
        prepare!
        CartPricing.call(cart: cart.reload, user: @user, platform: :whatsapp, district: district, locale: @locale)
      end

      def add(product_id, quantity = 1)
        product = sellable_product!(product_id)
        quantity = quantity.to_i.clamp(1, MAX_QUANTITY)
        row = trigger_row(product.id)
        target = (row&.quantity.to_i) + quantity
        change_quantity(product, row, target)
      end

      def set_quantity(product_id, quantity)
        quantity = quantity.to_i
        return remove(product_id) if quantity <= 0
        product = sellable_product!(product_id)
        change_quantity(product, trigger_row(product.id), quantity.clamp(1, MAX_QUANTITY))
      end

      def remove(product_id)
        product_id = product_id.to_i
        ensure_editable!(product_id)
        cart.remove_combo_bonus(product_id)
        cart.cart_items.where(product_id: product_id).destroy_all
        changed!
      end

      def clear
        cart.cart_items.destroy_all
        cart.update!(coupon_code: nil)
        changed!
      end

      # Stores the code even when the cart doesn't qualify yet: the pricing
      # then reports why and how close the customer is (coupon nudges).
      def apply_coupon(code)
        coupon = Ecommerce::Coupon.find_by(coupon_code: code.to_s.strip)
        raise Error, t("Ese cupón no existe", "That coupon doesn't exist") unless coupon
        ok, error = coupon.validate_redemption(user: @user, platform: :whatsapp)
        raise Error, error unless ok
        cart.update!(coupon_code: coupon.coupon_code)
        changed!
      end

      def remove_coupon
        cart.update!(coupon_code: nil)
        changed!
      end

      # Website/app cart of the matched account, if it has items.
      def web_cart
        return nil unless @user
        Ecommerce::Cart.where(user_id: @user.id, status: "active").order(:id).last.presence&.then { |c| c.cart_items.exists? ? c : nil }
      end

      def web_cart_items
        source = web_cart
        return [] unless source
        Globalize.with_locale(@locale) do
          source.cart_items.includes(:product).map { |i| { product_id: i.product_id, name: i.product&.name, quantity: i.quantity } }
        end
      end

      def import_web_cart
        source = web_cart
        return 0 unless source
        imported = 0
        source.cart_items.includes(:product).each do |item|
          next unless item.product&.active? && !item.free_product_line?
          next if source.combo_bonus_items(source.injecting_combo_for(item.product_id) || Ecommerce::ComboDiscount.new).map(&:id).include?(item.id)
          begin
            add(item.product_id, item.quantity)
            imported += 1
          rescue Error
            next
          end
        end
        imported
      end

      # Removes inactive products and injects the free-product coupon line,
      # like ApplicationController#ensure_free_product_in_cart on the web.
      def prepare!
        cart.remove_inactive_items
        coupon = Ecommerce::Coupon.active_free_product_for(:whatsapp)
        if coupon&.free_product_id && cart.cart_items.where.not(product_id: coupon.free_product_id).exists?
          item = cart.cart_items.find_by(product_id: coupon.free_product_id)
          if item
            item.update!(quantity: 1) if item.quantity != 1
          else
            cart.cart_items.create!(product_id: coupon.free_product_id, quantity: 1)
          end
        elsif coupon&.free_product_id
          # The free product alone is not an order.
          cart.cart_items.where(product_id: coupon.free_product_id).destroy_all
        end
      end

      private

      def change_quantity(product, row, target)
        if product.stockable && target > product.total_quantity.to_i
          raise Error, t("Solo quedan #{product.total_quantity.to_i} unidades de #{product.name}",
                         "Only #{product.total_quantity.to_i} units of #{product.name} left")
        end
        if row
          row.update!(quantity: target)
        else
          cart.cart_items.create!(product_id: product.id, quantity: target)
        end
        cart.sync_combo_bonus(product.id)
        changed!
      end

      # The customer's own row for a product. In a same-product combo the
      # oldest row is the trigger and later rows are the injected bonus.
      def trigger_row(product_id)
        cart.cart_items.where(product_id: product_id).order(:id).first
      end

      def ensure_editable!(product_id)
        free = Ecommerce::Coupon.active_free_product_for(:whatsapp)
        if free&.free_product_id == product_id
          raise Error, t("Ese producto es un regalo de la promoción", "That product is a gift from the promotion")
        end
      end

      def sellable_product!(product_id)
        product = Ecommerce::Product.find_by(id: product_id)
        raise Error, t("No encontré ese producto", "I couldn't find that product") unless product
        raise Error, t("#{product.name} ya no está disponible", "#{product.name} is no longer available") unless product.active?
        if product.stockable && product.total_quantity.to_i <= 0
          raise Error, t("#{product.name} está agotado", "#{product.name} is out of stock")
        end
        ensure_editable!(product.id)
        product
      end

      def changed!
        cart.touch
        Ecommerce::PayLink.void_open_for_cart!(cart)
        true
      end

      def t(es, en)
        @locale.to_s.start_with?("en") ? en : es
      end
    end
  end
end
