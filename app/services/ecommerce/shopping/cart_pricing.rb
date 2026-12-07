module Ecommerce
  module Shopping
    # One server-side price calculation for a cart: lines, combo discounts,
    # coupon (applied code or the always-on coupon), shipping and totals, plus
    # "nudges" (how close the customer is to the next promotion).
    #
    # The rules are ported from the web, which is the most complete version
    # today:
    #   - combos:  Ecommerce::ApplicationController#calculate_combo_discounts
    #   - coupons: Ecommerce::OrdersController#calculate_coupon
    #   - shipping: Ecommerce::Province.shipping_quote_usd (already shared)
    # The web and app controllers still use their own copies; moving them onto
    # this service is a follow-up (docs/whatsapp-shopper-plan.md, phase 8).
    #
    # Everything is computed in USD (the catalog unit) and returned in USD
    # cents plus PEN cents and a PEN display string.
    #
    # The caller must have set Current.platform (free-product coupon lines
    # depend on it) — CartService and the Shopping API do.
    class CartPricing
      def self.call(**kwargs)
        new(**kwargs).call
      end

      def initialize(cart:, user: nil, platform: :whatsapp, coupon_code: :from_cart, district: nil, locale: I18n.locale)
        @cart = cart
        @user = user
        @platform = platform.to_s
        @coupon_code = coupon_code == :from_cart ? cart.coupon_code : coupon_code
        @district = district
        @locale = locale
        @rate = Ecommerce::Shopping::Amounts.exchange_rate
      end

      def call
        Globalize.with_locale(@locale) do
          items = @cart.cart_items.includes(:product).order(:id).to_a
          lines = build_lines(items)
          subtotal_usd = lines.sum { |l| l[:line_usd] }

          combos = combo_discounts(items)
          combo_usd = combos.sum { |c| c[:discount_usd] }

          coupon_result = coupon_discount(items, subtotal_usd)
          coupon_usd = coupon_result[:discount_usd].to_f

          free_shipping = coupon_result[:free_shipping]
          shipping_usd = shipping_usd_for(free_shipping)

          total_usd = [subtotal_usd - combo_usd - coupon_usd, 0].max + shipping_usd.to_f

          {
            cart_id: @cart.id,
            currency: "PEN",
            exchange_rate: @rate.to_f,
            item_count: lines.sum { |l| l[:quantity] },
            lines: lines.map { |l| present_line(l) },
            combos: combos.map { |c| c.merge(amount: money(c[:discount_usd])).except(:discount_usd) },
            coupon: coupon_result[:coupon] && {
              code: coupon_result[:coupon].coupon_code,
              automatic: coupon_result[:automatic],
              applied: coupon_usd > 0 || free_shipping,
              free_shipping: free_shipping,
              amount: money(coupon_usd),
              error: coupon_result[:error]
            },
            subtotal: money(subtotal_usd),
            discount: money(combo_usd + coupon_usd),
            shipping: shipping_usd.nil? ? nil : money(shipping_usd),
            shipping_known: !shipping_usd.nil?,
            total: money(total_usd),
            total_usd_cents: Ecommerce::Shopping::Amounts.usd_cents(total_usd),
            subtotal_usd_cents: Ecommerce::Shopping::Amounts.usd_cents(subtotal_usd),
            discount_usd_cents: Ecommerce::Shopping::Amounts.usd_cents(combo_usd + coupon_usd),
            shipping_usd_cents: Ecommerce::Shopping::Amounts.usd_cents(shipping_usd.to_f),
            coupon_id: (coupon_usd > 0 || free_shipping) ? coupon_result[:coupon]&.id : nil,
            nudges: nudges(items, subtotal_usd, coupon_result, free_shipping)
          }
        end
      end

      private

      def money(usd)
        Ecommerce::Shopping::Amounts.amount(usd, @rate)
      end

      # ---------------------------------------------------------------- lines

      def build_lines(items)
        locked_ids = combo_bonus_item_ids
        free_product_id = Ecommerce::Coupon.active_free_product_for(@platform)&.free_product_id
        items.select(&:product).map do |item|
          unit = item.unit_price(@user).to_f
          {
            item: item,
            product_id: item.product_id,
            quantity: item.quantity.to_i,
            unit_usd: unit,
            line_usd: unit * item.quantity.to_i,
            bonus: locked_ids.include?(item.id),
            free_product: item.product_id == free_product_id
          }
        end
      end

      def present_line(l)
        product = l[:item].product
        {
          product_id: l[:product_id],
          name: product.name,
          image_url: Ecommerce::Shopping::ProductPresenter.image_url(product),
          quantity: l[:quantity],
          unit_price: money(l[:unit_usd]),
          line_total: money(l[:line_usd]),
          locked: l[:bonus] || l[:free_product],
          bonus: l[:bonus],
          free_product: l[:free_product]
        }
      end

      def combo_bonus_item_ids
        Ecommerce::ComboDiscount.active.where(inject_product_two: true).flat_map do |combo|
          @cart.combo_bonus_items(combo).map(&:id)
        end
      end

      # --------------------------------------------------------------- combos

      # Port of ApplicationController#calculate_combo_discounts, in USD.
      def combo_discounts(items)
        quantities = consolidated_quantities(items)
        return [] if quantities.empty?

        products = items.map(&:product).compact.index_by(&:id)
        Ecommerce::ComboDiscount.active.order(:id).filter_map do |combo|
          qty_1 = quantities[combo.product_id_1].to_i
          next if combo.qty_product_1.to_i <= 0 || qty_1 < combo.qty_product_1

          number_of_combos = qty_1 / combo.qty_product_1
          has_second = combo.product_id_2.present?

          if has_second
            qty_2 = quantities[combo.product_id_2].to_i
            if combo.product_id_1 == combo.product_id_2
              min_qty = combo.qty_product_1 + combo.qty_product_2.to_i
              next if qty_1 < min_qty
              number_of_combos = qty_1 / min_qty
            else
              next if combo.qty_product_2.to_i <= 0 || qty_2 < combo.qty_product_2
              number_of_combos = [number_of_combos, qty_2 / combo.qty_product_2].min
            end
          end

          discount_usd =
            if combo.percentage_discount?
              pct = combo.discount_amount.to_f / 100
              d = combo.qty_product_1 * price_of(products[combo.product_id_1]) * pct * number_of_combos
              d += combo.qty_product_2.to_i * price_of(products[combo.product_id_2]) * pct * number_of_combos if has_second
              d
            else
              combo.discount_amount.to_f * number_of_combos
            end

          {
            combo_id: combo.id,
            description: @locale.to_s.start_with?("en") ? combo.description_en : combo.description_es,
            times: number_of_combos,
            discount_usd: discount_usd
          }
        end
      end

      def consolidated_quantities(items)
        items.each_with_object(Hash.new(0)) { |item, acc| acc[item.product_id] += item.quantity.to_i }
      end

      def price_of(product)
        product ? product.current_price(@user).to_f : 0.0
      end

      # -------------------------------------------------------------- coupons

      def always_on_coupon
        Ecommerce::Coupon.active
          .where(always_on_active: true, whatsapp_enabled: true)
          .where.not(coupon_type: Ecommerce::Coupon.coupon_types[:free_product])
          .where("start_date IS NULL OR start_date <= ?", Time.current)
          .where("end_date IS NULL OR end_date >= ?", Time.current)
          .order(:id).first
      end

      # Port of OrdersController#calculate_coupon. Returns
      # { coupon:, automatic:, discount_usd:, free_shipping:, error:, missing: }
      def coupon_discount(items, subtotal_usd)
        automatic = @coupon_code.blank?
        coupon = automatic ? always_on_coupon : Ecommerce::Coupon.find_by(coupon_code: @coupon_code.to_s.strip)
        return { coupon: nil, discount_usd: 0, free_shipping: false } unless coupon
        if coupon.free_product?
          # Free-product coupons are applied by injecting the product at 1c
          # (CartService#prepare!), not as a discount line.
          return { coupon: nil, discount_usd: 0, free_shipping: false }
        end

        ok, error = coupon.validate_redemption(user: @user, platform: @platform)
        return failed(coupon, automatic, error) unless ok

        quantities = consolidated_quantities(items)
        line_total_for = ->(product_ids) {
          items.select { |i| product_ids.include?(i.product_id) }.sum { |i| i.unit_price(@user).to_f * i.quantity.to_i }
        }

        if coupon.minimum_quantity_applies
          product_id = coupon.minimum_quantity_product.to_i
          have = quantities[product_id].to_i
          if have < coupon.minimum_quantity.to_i
            name = Ecommerce::Product.find_by(id: product_id)&.name
            msg = I18n.t('controllers.orders.calculate_coupon.not_enough_quantity', product_name: name, minimum_quantity: coupon.minimum_quantity,
                         default: "Necesitas #{coupon.minimum_quantity} unidades de #{name}")
            return failed(coupon, automatic, msg).merge(missing: { product_id: product_id, product_name: name, quantity: coupon.minimum_quantity.to_i - have })
          end
          discount =
            if coupon.percentage_discount?
              line_total_for.call([product_id]) * coupon.discount_percentage_decimal.to_f / 100
            else
              coupon.discount_fixed.to_f
            end
          return applied(coupon, automatic, discount)
        end

        if coupon.combo_applies
          ids = coupon.combo_products.to_a.first.to_s.split(",").map(&:to_i)
          combos = ids.all? { |id| quantities[id].to_i > 0 } ? ids.map { |id| quantities[id].to_i }.min : 0
          if combos.zero?
            names = Ecommerce::Product.where(id: ids).map(&:name).join(", ")
            return failed(coupon, automatic, I18n.t('controllers.orders.calculate_coupon.no_combo_qualifying_products', product_names: names, default: "Agrega: #{names}"))
          end
          per_combo =
            if coupon.percentage_discount?
              Ecommerce::Product.where(id: ids).sum { |p| p.current_price(@user).to_f * coupon.discount_percentage_decimal.to_f / 100 }
            else
              coupon.discount_fixed.to_f
            end
          return applied(coupon, automatic, per_combo * combos)
        end

        case coupon.coupon_type
        when "percentage_discount"
          applied(coupon, automatic, subtotal_usd * coupon.discount_percentage_decimal.to_f / 100)
        when "fixed_discount_with_threshold"
          threshold = coupon.discount_threshold.to_f
          if subtotal_usd < threshold
            failed(coupon, automatic, I18n.t('controllers.orders.calculate_coupon.order_under_coupon_threshold', default: "El pedido no llega al mínimo del cupón"))
              .merge(missing: { amount_usd: threshold - subtotal_usd })
          else
            applied(coupon, automatic, coupon.discount_fixed.to_f)
          end
        when "fixed_discount_without_threshold"
          applied(coupon, automatic, coupon.discount_fixed.to_f)
        when "percentage_discount_per_product"
          ids = coupon.products.pluck(:id)
          total = line_total_for.call(ids)
          if total.zero?
            failed(coupon, automatic, I18n.t('controllers.orders.calculate_coupon.no_qualifying_products', default: "Ningún producto del carrito aplica"))
          else
            applied(coupon, automatic, total * coupon.discount_percentage_decimal.to_f / 100)
          end
        else
          failed(coupon, automatic, nil)
        end
      end

      def applied(coupon, automatic, discount_usd)
        { coupon: coupon, automatic: automatic, discount_usd: [discount_usd.to_f, 0].max, free_shipping: coupon.free_shipping?, error: nil }
      end

      def failed(coupon, automatic, error)
        # An always-on coupon that doesn't apply is simply not shown.
        return { coupon: nil, discount_usd: 0, free_shipping: false } if automatic
        { coupon: coupon, automatic: false, discount_usd: 0, free_shipping: false, error: error }
      end

      # ------------------------------------------------------------- shipping

      # nil when no district is known yet (before the address step).
      def shipping_usd_for(free_shipping)
        return nil if @district.blank?
        return 0.0 if free_shipping
        Ecommerce::Province.shipping_quote_usd(district: @district, cart: @cart, user: @user).to_f
      end

      # --------------------------------------------------------------- nudges

      def nudges(items, subtotal_usd, coupon_result, free_shipping)
        list = []
        quantities = consolidated_quantities(items)
        products = Ecommerce::Product.where(id: Ecommerce::ComboDiscount.active.pluck(:product_id_1)).index_by(&:id)

        Ecommerce::ComboDiscount.active.order(:id).each do |combo|
          have = quantities[combo.product_id_1].to_i
          need = combo.qty_product_1.to_i
          need += combo.qty_product_2.to_i if combo.product_id_2.present? && combo.product_id_1 == combo.product_id_2
          next if have.zero? || have >= need || need <= 0
          product = products[combo.product_id_1]
          next unless product
          list << {
            kind: "combo",
            product_id: product.id,
            product_name: product.name,
            missing_quantity: need - have,
            description: @locale.to_s.start_with?("en") ? combo.description_en : combo.description_es
          }
        end

        if (missing = coupon_result[:missing])
          if missing[:product_id]
            list << { kind: "coupon_quantity", product_id: missing[:product_id], product_name: missing[:product_name], missing_quantity: missing[:quantity], coupon_code: coupon_result[:coupon]&.coupon_code }
          elsif missing[:amount_usd]
            list << { kind: "coupon_threshold", missing: money(missing[:amount_usd]), coupon_code: coupon_result[:coupon]&.coupon_code }
          end
        end

        unless free_shipping
          free_shipping_gap = free_shipping_gap_usd(subtotal_usd)
          list << { kind: "free_shipping", missing: money(free_shipping_gap) } if free_shipping_gap
        end
        list
      end

      # Lima metropolitana is billed at a flat rate that drops above a cutoff.
      # Returns how much more the customer needs for the lower rate, when the
      # lower rate is free (the classic "free delivery over S/ X").
      def free_shipping_gap_usd(subtotal_usd)
        return nil if subtotal_usd <= 0
        province = @district.present? ? Ecommerce::Province.find_for_district(@district) : Ecommerce::Province.find_by(delivery_zone: "lima_metropolitana")
        return nil unless province&.lima_metropolitana?
        cutoff = Ecommerce::Control.get_control_value("flat_shipping_cutoff_amount").to_f
        over = Ecommerce::Control.get_control_value("flat_shipping_over_cutoff_rate").to_f
        return nil unless cutoff > 0 && over.zero? && subtotal_usd < cutoff
        cutoff - subtotal_usd
      end
    end
  end
end
