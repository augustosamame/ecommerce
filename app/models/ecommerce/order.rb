module Ecommerce
  class Order < ApplicationRecord

    paginates_per 200

    belongs_to :user
    belongs_to :cart, optional: true
    has_many :order_items, inverse_of: :order, dependent: :destroy
    accepts_nested_attributes_for :order_items, reject_if: :all_blank, allow_destroy: true
    belongs_to :coupon, optional: true
    has_many :proof_of_delivery_images, dependent: :destroy

    enum stage: {stage_new: 0, stage_paid: 1, stage_shipped: 2, stage_delivered: 3, stage_closed: 4, stage_void: 5, stage_pending: 6 }
    enum payment_status: {unpaid: 0, paid: 1, refunded: 2, payment_void: 3 }
    enum status: {active: 0, void: 2 }
    enum efact_type: {boleta: 0, factura: 1 }
    enum platform: {web: 0, app: 1, whatsapp: 2 }

    monetize :amount_cents, :shipping_amount_cents, :discount_amount_cents, with_model_currency: :currency

    before_create :stamp_usd_equivalent
    # Requests on a GlobalCanasta host (or from the GlobalCanasta app) set the
    # brand in Ecommerce::ThemeContext; stamp it so reporting and emails can
    # tell the two storefronts apart.
    before_create { self.globalcanasta_purchase = true if Ecommerce.globalcanasta_brand? }

    after_commit :notify_new_order, on: :create
    after_commit :create_and_notify_interakt_order_event, on: :create
    after_commit :blank_user_carts, on: :create
    after_commit :notify_unpaid_to_paid, on: :update, if: :saved_change_to_payment_status
    after_commit :fire_einvoice_worker, on: [:create, :update], if: :saved_change_to_payment_status?
    after_commit :set_stock_and_stage, on: [:create, :update], if: :saved_change_to_payment_status?
    after_commit :generate_discount_calculation, on: :create
    after_commit :revert_unpaid_cancellation_credits, on: :update, if: :saved_change_to_stage?
    after_commit :void_new_flow_einvoice, on: :update, if: :saved_change_to_stage?
    after_commit :notify_whatsapp_shopper, on: :update, if: :whatsapp?

    attr_accessor :product_line_1, :product_line_2, :product_line_3, :product_line_4

    def self.interakt_create_users_with_tags
      #User.where('id <= ?', 7020).order(id: :desc).each do |user|
      User.all.order(id: :desc).each do |user|
        puts "user #{user.id} sent to interakt"
        b = InteraktSyncWorker.perform_async(user.id)
        puts b
        sleep 2
      end
    end

    def create_and_notify_interakt_order_event
      # WhatsApp shopper orders are confirmed in their own chat (new number);
      # Interakt would send a second confirmation from the old number.
      return if whatsapp?
      unless Rails.env == "development"

        InteraktSyncWorker.perform_async(self.user.id)

        require 'csv'

        # Build the per-line-item rows for the WhatsApp template. An order
        # with no items (e.g. one that failed mid-creation) leaves this empty,
        # which used to crash on `array_of_hashes.first.keys` — bail out and
        # skip the Interakt notification rather than raising.
        array_of_hashes = self.order_items.map{|oi| {product_name: oi.product.name, product_price: oi.price.to_f, product_quantity: oi.quantity, product_total: (oi.price * oi.quantity).to_f}}
        return if array_of_hashes.empty?

        headers = array_of_hashes.first.keys

        # Convert the array of hashes to a CSV string
        csv_string = CSV.generate(quote_char: '', row_sep: '|') do |csv|
          csv << headers
          array_of_hashes.each do |hash|
            csv << hash.values
          end
        end

        Interakt.new.create_event({
          user_id: self.user.id,
          event: "order_placed",
          traits: {
            order_id: self.id,
            order_amount: self.amount.to_f,
            order_payment_status: self.payment_status,
            order_shipping_address: self.friendly_shipping_address,
            order_shipping_amount: self.shipping_amount.to_f,
            order_discount_amount: self.discount_amount.to_f,
            order_created_at: self.created_at.to_s,
            order_items: csv_string
          }
        })
        if Ecommerce::Shopping::Events.notices_via_crm?
          Ecommerce::Shopping::Events.emit_notice("notice.order_placed", user: self.user, order: self)
        else
          Interakt.new.send_message({
            user_id: self.user.id,
            template: "new_placed_order",
            language_code: "es",
            header_values: [],
            body_values: [self.user.name, self.id, "#{self.currency} #{self.amount.to_s}", self.friendly_shipping_address, "1"],
            button_values: {"0": ["#{self.id}"]}
          })
        end
        SendUnpaidToPaidInteraktWorker.perform_in(6.hours, self.id)

        SendExpoPushWorker.perform_async(
          self.user.id,
          "¡Pedido recibido!",
          "Tu pedido ##{self.id} por #{self.currency} #{self.amount} fue creado. Te avisaremos cuando lo enviemos.",
          { type: "order_placed", order_id: self.id }
        )
        SendUnpaidOrderPushWorker.perform_in(6.hours, self.id)
      end
    end

    # WhatsApp shopper: tell the CRM about payment and delivery progress
    # (Ecommerce::Shopping::Events). Shipped/delivered come from backoffice
    # stage changes.
    def notify_whatsapp_shopper
      if saved_change_to_payment_status? && paid?
        Ecommerce::PayLink.where(order_id: id).where.not(status: :paid).update_all(status: Ecommerce::PayLink.statuses[:paid], paid_at: Time.current, updated_at: Time.current)
        cart&.update_columns(status: Ecommerce::Cart.statuses[:closed]) if cart&.active?
        Ecommerce::Shopping::Events.emit("order.paid", order: self)
      end
      if saved_change_to_stage?
        Ecommerce::Shopping::Events.emit("order.shipped", order: self) if stage_shipped?
        Ecommerce::Shopping::Events.emit("order.delivered", order: self) if stage_delivered?
      end
    end

    def notify_new_order
      SendOrderEmailsWorker.perform_in(30.seconds, self.id)
      #TwilioIntegration.new.send_sms_to_number("A new Order ##{self.id} has been placed", '51989080023') if Rails.env == "production"
      SlackIntegration.new.send_slack_to_channel("A new Order ##{self.id} has been placed: https://expatshop.pe/store/backoffice/orders/#{self.id}", "#store-orders")
      #FB Conversions API
      FacebookConversionsWorker.perform_async('Purchase', {
        email: self.user.email,
        user_id: self.user.id,
        value: self.amount.to_f,
        currency: self.currency,
        event_source_url: "https://expatshop.pe/store/checkout"
      }) if Rails.env == "production"
    end

    def blank_user_carts
      # Close the user's *older* active carts after a successful order. We
      # must avoid touching:
      #   1. self.cart_id — the cart this very order references. Destroying
      #      or repurposing it breaks referential integrity (this was the
      #      root cause of the `array_of_hashes.first.keys` crash on empty
      #      orders, since the cart row vanished afterwards).
      #   2. Any cart created at or after this order, including the fresh
      #      active basket spun up by
      #      CheckoutController#close_cart_and_create_new.
      # Closing instead of destroying also preserves history — `destroy_all`
      # was wiping data useful for analytics and any audit/refund lookups.
      Cart.where(user_id: self.user_id, status: 'active')
          .where('created_at < ?', self.created_at)
          .where.not(id: self.cart_id)
          .update_all(status: 'closed')
    end

    def fire_einvoice_worker
      CreateEinvoiceWorker.perform_async(self.id) unless self.payment_status == "unpaid"
    end

    def notify_unpaid_to_paid
      if self.payment_status == "paid" && Time.now > (self.created_at + 1.minute)
        SendUnpaidToPaidEmailsWorker.perform_async(self.id)
        SendExpoPushWorker.perform_async(
          self.user_id,
          "¡Pago confirmado!",
          "Recibimos el pago de tu pedido ##{self.id}. ¡Estamos preparando tu envío!",
          { type: "order_paid", order_id: self.id }
        )
      end
    end

    def set_stock_and_stage
      if self.payment_status == "paid"
        self.update_columns(stage: "stage_paid") if self.stage == "stage_new"
        self.order_items.where(status: "active").each do |ol|
          ol.product.update(total_quantity: ol.product.total_quantity -= ol.quantity)
        end
        #TwilioIntegration.new.send_sms_to_user("Your ExpatShop Order No. #{self.id} has been Paid! We will let you know when we ship.", self.user.id) if Rails.env == "production"
        schedule_restock_reminders
        Campaign.send_recipients(self.id)
      end
    end

    # Intelligent restocking: for each paid line whose product has
    # `days_to_restock` set, cancel any pending reminder for the same
    # (user, product) and schedule a new push notification at
    # `Time.current + (days_to_restock * quantity).days`. The worker
    # re-validates the reminder's status at fire time, so cancelled
    # reminders never deliver even if their Sidekiq job is already
    # in the scheduled set.
    def schedule_restock_reminders
      return if self.user_id.blank?

      self.order_items.where(status: "active").includes(:product).each do |item|
        product = item.product
        next unless product
        days = product.days_to_restock.to_i
        next unless days > 0
        qty = item.quantity.to_i
        next unless qty > 0

        Ecommerce::RestockReminder
          .for_user_product(self.user_id, product.id)
          .pending
          .update_all(
            status:     Ecommerce::RestockReminder.statuses[:cancelled],
            updated_at: Time.current
          )

        fires_at = Time.current + (days * qty).days
        reminder = Ecommerce::RestockReminder.create!(
          user_id:         self.user_id,
          product_id:      product.id,
          order_id:        self.id,
          order_item_id:   item.id,
          quantity:        qty,
          days_to_restock: days,
          status:          :pending,
          fires_at:        fires_at
        )

        SendRestockReminderWorker.perform_at(fires_at, reminder.id)
      end
    rescue => e
      Rails.logger.warn("[RestockReminder] schedule failed for order #{self.id}: #{e.class}: #{e.message}")
      Rollbar.warning(e, order_id: self.id) if defined?(Rollbar)
    end

    def friendly_stage
      I18n.translate("model.order.#{self.stage}")
    end

    def friendly_shipping_address
      found = Address.find_by(id: self.shipping_address_id)
      "#{found.try(:name)} - #{found.try(:street)} - #{found.try(:district)}"
    end

    def friendly_billing_address
      found = Address.find_by(id: self.billing_address_id)
      "#{found.try(:name)} - #{found.try(:street)} - #{found.try(:district)}"
    end

    def shipping_address
      Address.find_by(id: self.shipping_address_id)
    end

    def billing_address
      Address.find_by(id: self.billing_address_id)
    end

    # When the ORDER is voided (stage → stage_void), void its comprobante in
    # the NEW invoicing platform (→ Nubefact anulación). Gated to the new
    # flow only (NEW_INVOICING or the DUAL_INVOICING_TEST parallel run); the
    # legacy production processor flow is deliberately untouched. Idempotent:
    # fires only on the first non-void → stage_void transition, and only when
    # a comprobante was actually emitted.
    def void_new_flow_einvoice
      return unless self.stage_void?
      prior_stage = saved_change_to_stage&.first
      return if prior_stage == 'stage_void'
      return if self.efact_number.blank?
      return unless ENV['NEW_INVOICING'] == 'true' || ENV['DUAL_INVOICING_TEST'] == 'true'
      VoidEinvoiceWorker.perform_async(self.id)
    end

    # SUNAT observations for website comprobantes (B001/F001): customer name +
    # phone + the order's special delivery instructions. Previously boletas
    # sent only the comments and the factura string had an unclosed paren.
    # True once the new invoicing platform is the live processor: it then
    # owns the correlativo. The dual/parallel run (DUAL_INVOICING_TEST) does
    # NOT qualify — Sinergia is still the legal issuer and keeps numbering.
    def new_invoicing_owns_numbering?
      ENV["NEW_INVOICING"] == "true"
    end

    def einvoice_observation
      parts = []
      parts << "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})".strip
      parts << self.delivery_comments if self.delivery_comments.present?
      parts.join(" - ")
    end

    def smart_date_invoice
      if (Time.now - 5.hours).hour < 8
        return (Time.now - 5.hours - 1.day).to_s[0..9]
      else
        return (Time.now - 5.hours).to_s[0..9]
      end
    end


    # True when the customer's real charge (Culqi / PagoEfectivo) was made in
    # soles. Points rows are USD-denominated and tagged "usd"; legacy rows
    # (NULL currency, pre-migration) count as USD.
    def payments_in_pen?
      Payment.where(order_id: id).where("LOWER(currency) = 'pen'").exists?
    end

    def generate_einvoice
      order_billing_address = Address.find_by(id: self.billing_address_id)
      invoice_lines_array = Array.new
      line = 0
      weight = 0.0
      total_order_amount = (self.amount).to_f - (self.points_redeemed_amount.to_f / 100)
      discount_total = ((self.discount_amount).to_f.abs + (self.points_redeemed_amount.to_f / 100)) / 1.18

      # Soles-paid orders must be invoiced in soles at the WEBSITE rate they
      # were actually charged (Culqi/PagoEfectivo charge = USD total x the
      # Control exchange_rate stamped on the order). The web checkout stores
      # the order itself in USD, so the paid currency comes from the payment
      # rows. Dollar-paid orders keep the USD payload (converted downstream
      # at the SUNAT rate).
      pen_paid = self.currency.to_s.upcase != "PEN" && payments_in_pen?
      efact_rate = pen_paid ? (self.exchange_rate.presence || Ecommerce::Control.get_control_value("exchange_rate")).to_f : 1.0
      efact_currency = pen_paid ? "PEN" : (self.currency.presence || "USD")
      total_order_amount = (total_order_amount * efact_rate).round(2)
      discount_total = (discount_total * efact_rate).round(2)
      #since igv amount is taken by certifact as the sum of igv lines, the igv in tax lines need to be reduced based on the discount
      OrderItem.where(order_id: self.id).includes(:product).each do |item|
        invoice_lines_array << {name: item.product.name, quantity: item.quantity, product_id: item.product.id, price_total: ((item.price * item.quantity).to_f * efact_rate).round(2), price_subtotal: (item.price.to_f * efact_rate).round(4), weight: (item.quantity * item.product.weight).to_f }
        igv_found = item.product.product_taxes.find_by(tax_id: Ecommerce::Tax.first.try(:id))
        weight += (item.quantity * item.product.weight).to_f
        if igv_found
          invoice_lines_array[line][:igv_tax] = true
          invoice_lines_array[line][:igv_amount] = igv_found.try(:tax_amount)
        else
          invoice_lines_array[line][:igv_tax] = false
          invoice_lines_array[line][:igv_amount] = 0
        end
        isc_found = item.product.product_taxes.find_by(tax_id: Ecommerce::Tax.second.try(:id))
        if isc_found
          invoice_lines_array[line][:isc_tax] = true
          invoice_lines_array[line][:isc_amount] = isc_found.try(:tax_amount)
        else
          invoice_lines_array[line][:isc_tax] = false
          invoice_lines_array[line][:isc_amount] = 0
        end
        line +=1
      end
      if self.shipping_amount_cents > 0
        shipping_in_currency = (shipping_amount.to_f * efact_rate).round(2)
        invoice_lines_array << {name: "Costo de envío (shipping)", quantity: 1, product_id: 1000, price_total: shipping_in_currency, price_subtotal: shipping_in_currency, igv_tax: true, igv_amount: 18 }
      end

      case self.payment_status
        when "paid"
          return false if efact_number
          case self.efact_type
            when "boleta"
              invoice_hash = {
                einvoice_type: "boleta",
                number: "B#{Ecommerce.serie_boleta}-#{Ecommerce::Control.find_by!(name: "next_boleta_number").integer_value}",
                currency_id: efact_currency,
                id: self.id,
                zip: "030101",
                catalog_06_id: (self.required_doc.blank? || self.required_doc.try(:strip).try(:length) == 8) ? "1 - DNI" : "4 - CARNET DE EXTRANJERIA",
                partner_id: "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                #client_name: "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                company_id: Ecommerce.company_legal_name,
                email: self.user.email,
                vat: self.required_doc || "",
                company_id_city: Ecommerce.company_city,
                company_id_street: Ecommerce.company_street,
                date_invoice: smart_date_invoice,
                payment_term_id: "Contado",
                date: smart_date_invoice,
                amount_total: total_order_amount,
                discount_total: discount_total,
                weight: weight,
                observation: einvoice_observation,
                company_id_zip: 33,
                partner_shipping_id: "shipping_id",
                company_id_vat: Ecommerce.company_vat,
                street: order_billing_address.try(:street).to_s[0, 84],
                district_id: normalize_district_for_einvoice(order_billing_address),
                province_id: order_billing_address.try(:city),
                state_id: order_billing_address.try(:state),
                invoice_line_ids: invoice_lines_array
              }
              correlativo_to_update_on_200 = Ecommerce::Control.find_by!(name: "next_boleta_number")
            when "factura"
              invoice_hash = {
                einvoice_type: "factura",
                number: "F#{Ecommerce.serie_factura}-#{Ecommerce::Control.find_by!(name: "next_factura_number").integer_value}",
                currency_id: efact_currency,
                id: self.id,
                zip: "030101",
                catalog_06_id: "6 - RUC",
                partner_id: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:razon_social) + " (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                company_id: Ecommerce.company_legal_name,
                #client_name: "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                email: self.user.email,
                vat: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:vat),
                company_id_city: Ecommerce.company_city,
                company_id_street: Ecommerce.company_street,
                date_invoice: smart_date_invoice,
                payment_term_id: "Contado",
                date: smart_date_invoice,
                amount_total: total_order_amount,
                discount_total: discount_total,
                weight: weight,
                observation: einvoice_observation,
                company_id_zip: 33,
                partner_shipping_id: "shipping_id",
                company_id_vat: Ecommerce.company_vat,
                street: order_billing_address.try(:street).to_s[0, 84],
                district_id: normalize_district_for_einvoice(order_billing_address),
                province_id: order_billing_address.try(:city),
                state_id: order_billing_address.try(:state),
                street_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:address),
                district_id_razon_social: "",
                province_id_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:city),
                state_id_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:city),
                invoice_line_ids: invoice_lines_array
              }
              correlativo_to_update_on_200 = Ecommerce::Control.find_by!(name: "next_factura_number")
          end
        when "refunded"
          return false if !efact_number || efact_refund_number
          case self.efact_number[0]
            when "B"
              invoice_hash = {
                einvoice_type: "nota_de_credito",
                number: "B#{Ecommerce.serie_nota_de_credito}-#{Ecommerce::Control.find_by!(name: "next_nota_de_credito_boleta_number").integer_value}",
                affected_document: self.efact_number,
                currency_id: efact_currency,
                id: self.id,
                zip: "030101",
                catalog_06_id: (self.required_doc.blank? || self.required_doc.try(:strip).try(:length) == 8) ? "1 - DNI" : "4 - CARNET DE EXTRANJERIA",
                partner_id: "#{self.user.first_name} #{self.user.last_name}",
                company_id: Ecommerce.company_legal_name,
                #client_name: "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                email: self.user.email,
                vat: self.amount.to_i >= 210 ? self.required_doc : "",
                company_id_city: Ecommerce.company_city,
                company_id_street: Ecommerce.company_street,
                date_invoice: smart_date_invoice,
                payment_term_id: "Contado",
                date: smart_date_invoice,
                amount_total: total_order_amount,
                company_id_zip: 33,
                partner_shipping_id: "shipping_id",
                company_id_vat: Ecommerce.company_vat,
                street: order_billing_address.try(:street).to_s[0, 84],
                district_id: normalize_district_for_einvoice(order_billing_address),
                province_id: order_billing_address.try(:city),
                state_id: order_billing_address.try(:state),
                invoice_line_ids: invoice_lines_array
              }
              correlativo_to_update_on_200 = Ecommerce::Control.find_by!(name: "next_nota_de_credito_boleta_number")
            when "F"
              invoice_hash = {
                einvoice_type: "nota_de_credito",
                number: "F#{Ecommerce.serie_nota_de_credito}-#{Ecommerce::Control.find_by!(name: "next_nota_de_credito_factura_number").integer_value}",
                affected_document: self.efact_number,
                currency_id: efact_currency,
                id: self.id,
                zip: "030101",
                catalog_06_id: "6 - RUC",
                partner_id: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:razon_social),
                company_id: Ecommerce.company_legal_name,
                #client_name: "#{self.user.first_name} #{self.user.last_name} (#{self.user.username.to_s.gsub(/:\d+$/, '')})",
                email: self.user.email,
                vat: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:vat),
                company_id_city: Ecommerce.company_city,
                company_id_street: Ecommerce.company_street,
                date_invoice: smart_date_invoice,
                payment_term_id: "Contado",
                date: smart_date_invoice,
                amount_total: total_order_amount,
                company_id_zip: 33,
                partner_shipping_id: "shipping_id",
                company_id_vat: Ecommerce.company_vat,
                street: order_billing_address.try(:street).to_s[0, 84],
                district_id: normalize_district_for_einvoice(order_billing_address),
                province_id: order_billing_address.try(:city),
                state_id: order_billing_address.try(:state),
                street_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:address),
                district_id_razon_social: "",
                province_id_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:city),
                state_id_razon_social: Ecommerce::DataBizInvoice.find_by(user_id: self.user.id).try(:city),
                invoice_line_ids: invoice_lines_array
              }
              correlativo_to_update_on_200 = Ecommerce::Control.find_by!(name: "next_nota_de_credito_factura_number")
          end
        when "payment_void"
          return false if !efact_number
          invoice_hash = {
            einvoice_type: "anulacion",
            affected_document: self.efact_number,
            void_reason: "Cancelación"
          }
        else
          invoice_hash = {
            error: "invoice is unpaid"
          }
      end

      # When NEW_INVOICING=true, route einvoices to the new invoicing platform
      # gateway instead of posting directly to efact_sunat_admin. False or missing
      # keeps the current behavior (destination/token from the Control model).
      if ENV["NEW_INVOICING"] == "true"
        einvoice_url   = ENV.fetch("NEW_INVOICING_URL")   { Ecommerce::Control.find_by(name: "new_invoicing_url")&.text_value }
        einvoice_token = ENV.fetch("NEW_INVOICING_TOKEN") { Ecommerce::Control.find_by(name: "new_invoicing_token")&.text_value }
      else
        einvoice_url   = Ecommerce::Control.find_by(name: "efact_url").text_value
        einvoice_token = Ecommerce::Control.find_by!(name: "efact_token").text_value
      end

      # Post-cutover the invoicing platform owns the correlativo: send no
      # number and let it claim one atomically (Series#claim_number!, under a
      # row lock). The engine's own counter was a stale read-then-write and
      # could hand the same number to two documents. Pre-cutover (Sinergia /
      # dual run) nothing changes.
      if new_invoicing_owns_numbering?
        invoice_hash = invoice_hash.except(:number)
        correlativo_to_update_on_200 = nil
      end

      url = URI(einvoice_url)
      puts "invoice_hash: #{invoice_hash.to_json} sent to #{url}"
      Rails.logger.debug "invoice_hash: #{invoice_hash.to_json} sent to #{url}"
      http = Net::HTTP.new(url.host, url.port)
      http.use_ssl = true if url.scheme == "https"
      request = Net::HTTP::Post.new(url)
      request["Content-Type"] = 'application/json'
      #TODO add type of authentication field in backoffice to support Bearer Token
      request["Authorization"] = "Bearer #{einvoice_token}"
      request["Cache-Control"] = 'no-cache'
      request.body = invoice_hash.to_json
      self.update_columns(efact_sent_text: invoice_hash.to_json)
      response = http.request(request)
      # TEMPORARY parallel-run gate (efact-supplier migration): mirrors the
      # payload to the new invoicing platform → Nubefact sandbox. Never
      # affects the legal flow below. See PROD_INVOICING_SETUP.md §Dual mode.
      post_shadow_einvoice_to_new_invoicing(invoice_hash)
      if response.code == "200"
        response_body = JSON.parse(response.read_body)
        if response.read_body && response_body["response_text"] == "OK"
          case invoice_hash[:einvoice_type]
            when "nota_de_credito"
              # When the platform assigned the number it comes back in the response.
              assigned = response_body["number"].presence || invoice_hash[:number]
              self.update_columns(efact_response_text: "OK", efact_refund_url: response_body["response_url"], efact_refund_number: assigned )
            when "anulacion"
              self.update_columns(efact_response_text: "OK", efact_void_url: response_body["response_url"] )
            else
              assigned = response_body["number"].presence || invoice_hash[:number]
              self.update_columns(efact_response_text: "OK", efact_invoice_url: response_body["response_url"], efact_number: assigned )
          end
          correlativo_to_update_on_200.update_columns(integer_value: correlativo_to_update_on_200.integer_value + 1) if correlativo_to_update_on_200
        else
          self.update_columns(efact_response_text: "Internal Error #{response.code} - #{response_body["response_text"]}")
          AdminMailer.einvoice_error_email(self).deliver! #unless Rails.env == "development"
        end
        return response_body.to_json
      else
        self.update_columns(efact_response_text: "Internal Error #{response.code}")
        AdminMailer.einvoice_error_email(self).deliver! #unless Rails.env == "development"
        return response.read_body
      end
    end

    # TEMPORARY (efact-supplier migration parallel-run): while
    # DUAL_INVOICING_TEST=true and NEW_INVOICING is not yet enabled, every
    # einvoice payload (boleta/factura/NC/anulación) is ALSO posted to the new
    # invoicing platform gateway, which forwards to the Nubefact sandbox and
    # auto-generates the guía de remisión — a full shadow of the production
    # flow for validation. Strictly non-fatal: any failure here is logged and
    # swallowed so the legal comprobante path (current production processor)
    # is never affected. Remove this method and the call site together with
    # the DUAL_INVOICING_TEST env var at cutover (NEW_INVOICING=true).
    def post_shadow_einvoice_to_new_invoicing(invoice_hash)
      return unless ENV["DUAL_INVOICING_TEST"] == "true"
      return if ENV["NEW_INVOICING"] == "true" # already routed to the platform

      shadow_url   = ENV.fetch("NEW_INVOICING_URL")   { Ecommerce::Control.find_by(name: "new_invoicing_url")&.text_value }
      shadow_token = ENV.fetch("NEW_INVOICING_TOKEN") { Ecommerce::Control.find_by(name: "new_invoicing_token")&.text_value }
      if shadow_url.blank? || shadow_token.blank?
        Rails.logger.warn("[DualInvoicingTest] order #{self.id}: new_invoicing_url/token not configured; shadow skipped")
        return
      end

      url = URI(shadow_url)
      http = Net::HTTP.new(url.host, url.port)
      http.use_ssl = true if url.scheme == "https"
      http.open_timeout = 10
      http.read_timeout = 90
      shadow_request = Net::HTTP::Post.new(url)
      shadow_request["Content-Type"] = "application/json"
      shadow_request["Authorization"] = "Bearer #{shadow_token}"
      shadow_request.body = invoice_hash.to_json
      shadow_response = http.request(shadow_request)
      Rails.logger.info("[DualInvoicingTest] order #{self.id} #{invoice_hash[:number]}: #{shadow_response.code} #{shadow_response.body.to_s[0, 200]}")
    rescue => e
      Rails.logger.error("[DualInvoicingTest] order #{self.id}: #{e.class}: #{e.message}")
      Rollbar.warning(e, order_id: self.id) if defined?(Rollbar)
    end

    def normalize_district_for_einvoice(order_billing_address)
      return nil if order_billing_address.nil?

      if order_billing_address.district
        if order_billing_address.district.starts_with?("Lima Metropolitana - ") || order_billing_address.district.starts_with?("Lima Provincia - ")
          return order_billing_address.district.gsub("Lima Metropolitana - ", "").gsub("Lima Provincia - ", "").strip
        elsif order_billing_address.city.present?
          return order_billing_address.district.gsub("#{order_billing_address.city} - ", "").strip
        else
          # "Lambayeque - Chiclayo" with no city: the district is after the
          # dash (gsub(" - ") used to glue them into "LambayequeChiclayo",
          # which has no ubigeo, so the guía had no punto de llegada).
          return order_billing_address.district.split(" - ", 2).last.strip
        end
      else
        return order_billing_address.district
      end
    end

    def clear_einvoice
      self.efact_sent_text = nil
      self.efact_response_text = nil
      self.efact_invoice_url = nil
      self.efact_number = nil
      self.efact_void_url = nil
      self.save
    end

    def generate_discount_calculation
      Rails.logger.info "=== DISCOUNT CALCULATION DEBUG ==="
      Rails.logger.info "Order ID: #{self.id}"
      Rails.logger.info "Cart ID: #{self.cart_id}"
      Rails.logger.info "User ID: #{self.user_id}"
      Rails.logger.info "After commit callback triggered for order creation"
      
      calculation_details = []
      
      begin
        # Get the cart that was used for this order
        original_cart = self.cart
        Rails.logger.info "Original cart found: #{original_cart.present?}"
        unless original_cart
          error_msg = "ERROR: No cart found for this order (Cart ID: #{self.cart_id})"
          Rails.logger.error error_msg
          self.update_column(:discount_calculation, error_msg)
          return
        end
        
        # Calculate cart subtotal before discounts
        cart_subtotal = 0
        calculation_details << "=== CART ANALYSIS ==="
        calculation_details << "Cart ID: #{original_cart.id}"
        
        original_cart.cart_items.includes(:product).each do |cart_item|
          item_total = cart_item.line_total(self.user)
          cart_subtotal += item_total
          calculation_details << "- #{cart_item.product.name}: #{cart_item.quantity} × #{cart_item.product.current_price(self.user)} = #{item_total}"
        end
        
        calculation_details << "Cart Subtotal: #{cart_subtotal}"
        calculation_details << ""
        
        # Check for combo discounts
        combo_discount_applied = check_combo_discounts(original_cart, calculation_details)
        
        # Check for coupon discounts
        coupon_discount_applied = check_coupon_discounts(original_cart, cart_subtotal, calculation_details)
        
        # Points redemption
        if self.points_redeemed_amount && self.points_redeemed_amount > 0
          calculation_details << "=== POINTS REDEMPTION ==="
          calculation_details << "Points redeemed: #{self.points_redeemed_amount} cents"
          calculation_details << ""
        end
        
        # Final calculation
        calculation_details << "=== FINAL TOTALS ==="
        calculation_details << "Cart Subtotal: #{cart_subtotal}"
        calculation_details << "Coupon Discount: -#{self.discount_amount}"
        calculation_details << "Points Redeemed: -#{self.points_redeemed_amount || 0} cents"
        calculation_details << "Shipping: +#{self.shipping_amount}"
        calculation_details << "Final Amount: #{self.amount}"
        
        # Update the discount_calculation field
        final_calculation = calculation_details.join("\n")
        Rails.logger.info "Final calculation length: #{final_calculation.length} characters"
        Rails.logger.info "About to save discount_calculation to database"
        
        self.update_column(:discount_calculation, final_calculation)
        
        Rails.logger.info "Successfully saved discount_calculation to order #{self.id}"
        
      rescue => e
        # Log the error for debugging
        Rails.logger.error "Discount calculation failed for Order #{self.id}: #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        
        # Save error details to the field
        error_details = []
        error_details << "=== DISCOUNT CALCULATION ERROR ==="
        error_details << "Order ID: #{self.id}"
        error_details << "Error: #{e.message}"
        error_details << "Timestamp: #{Time.current}"
        error_details << ""
        error_details << "=== ORDER SUMMARY ==="
        error_details << "Cart ID: #{self.cart_id}"
        error_details << "User ID: #{self.user_id}"
        error_details << "Coupon ID: #{self.coupon_id}"
        error_details << "Discount Amount: #{self.discount_amount}"
        error_details << "Points Redeemed: #{self.points_redeemed_amount}"
        error_details << "Final Amount: #{self.amount}"
        error_details << ""
        error_details << "Note: This error occurred during discount calculation but did not prevent order creation."
        
        # Store error in discount_calculation field
        self.update_column(:discount_calculation, error_details.join("\n"))
        Rails.logger.info "Saved error details to discount_calculation field for order #{self.id}"
      end
    end
    
    private

    # Stamp the FX rate at order time and pre-compute USD equivalents.
    # Reports across mixed-currency orders rely on these columns since the
    # `Control` exchange_rate value can change after the order is placed.
    def stamp_usd_equivalent
      rate = Ecommerce::Control.get_control_value("exchange_rate").to_d rescue nil
      rate = BigDecimal("3.8") if rate.nil? || rate <= 0
      self.exchange_rate ||= rate

      cur = (self.currency || "usd").to_s.downcase
      effective_rate = self.exchange_rate
      self.amount_usd_cents          = to_usd_cents(self.amount_cents,          cur, effective_rate)
      self.shipping_amount_usd_cents = to_usd_cents(self.shipping_amount_cents, cur, effective_rate)
      self.discount_amount_usd_cents = to_usd_cents(self.discount_amount_cents, cur, effective_rate)
    end

    def to_usd_cents(cents, currency, rate)
      return nil if cents.nil?
      return cents.to_i if currency == "usd"
      return (cents.to_d / rate).round.to_i if rate && rate > 0
      nil
    end

    def check_combo_discounts(cart, calculation_details)
      begin
        calculation_details << "=== COMBO DISCOUNT CHECK ==="
        
        # Get all active combo discounts
        combo_discounts = Ecommerce::ComboDiscount.active
        
        if combo_discounts.empty?
          calculation_details << "No active combo discounts found"
          calculation_details << ""
          return false
        end
        
        combo_applied = false
        combo_discounts.each do |combo|
          # Check if cart has the required products
          product_1_items = cart.cart_items.where(product_id: combo.product_id_1)
          product_2_items = combo.product_id_2.present? ? cart.cart_items.where(product_id: combo.product_id_2) : []
          
          if product_1_items.present? && (combo.product_id_2.blank? || product_2_items.present?)
            product_1_qty = product_1_items.sum(:quantity)
            product_2_qty = combo.product_id_2.present? ? product_2_items.sum(:quantity) : 0
            
            calculation_details << "Combo: #{combo.name || 'Unnamed Combo'}"
            calculation_details << "- Required: #{combo.product_1 || 'Product ID ' + combo.product_id_1.to_s} (#{combo.qty_product_1})"
            calculation_details << "- Found: #{product_1_qty} units"
            
            if combo.product_id_2.present?
              calculation_details << "- Required: #{combo.product_2 || 'Product ID ' + combo.product_id_2.to_s} (#{combo.qty_product_2 || 1})"
              calculation_details << "- Found: #{product_2_qty} units"
            end
            
            # Check if requirements are met
            requirements_met = product_1_qty >= combo.qty_product_1
            if combo.product_id_2.present?
              requirements_met = requirements_met && product_2_qty >= (combo.qty_product_2 || 1)
            end
            
            if requirements_met
              calculation_details << "✓ Combo requirements met"
              combo_applied = true
            else
              calculation_details << "✗ Combo requirements not met"
            end
          end
        end
        
        calculation_details << "Combo discount applied: #{combo_applied ? 'Yes' : 'No'}"
        calculation_details << ""
        combo_applied
      rescue => e
        calculation_details << "ERROR in combo discount check: #{e.message}"
        calculation_details << ""
        false
      end
    end
    
    def check_coupon_discounts(cart, cart_subtotal, calculation_details)
      begin
        calculation_details << "=== COUPON DISCOUNT CHECK ==="
        
        if self.coupon.blank?
          calculation_details << "No coupon applied"
          calculation_details << ""
          return false
        end
        
        coupon = self.coupon
        calculation_details << "Coupon Code: #{coupon.coupon_code}"
        calculation_details << "Coupon Type: #{coupon.coupon_type}"
        
        case coupon.coupon_type
        when "percentage_discount"
          discount_percentage = coupon.discount_percentage_decimal || 0
          calculated_discount = cart_subtotal * (discount_percentage / 100)
          calculation_details << "Discount Percentage: #{discount_percentage}%"
          calculation_details << "Calculated Discount: #{cart_subtotal} × #{discount_percentage}% = #{calculated_discount}"
          
        when "fixed_discount_with_threshold"
          threshold = coupon.discount_threshold || 0
          fixed_discount = coupon.discount_fixed || 0
          calculation_details << "Discount Threshold: #{threshold}"
          calculation_details << "Cart Subtotal: #{cart_subtotal}"
          if cart_subtotal >= threshold
            calculation_details << "✓ Threshold met - Fixed discount applied: #{fixed_discount}"
          else
            calculation_details << "✗ Threshold not met - No discount"
          end
          
        when "fixed_discount_without_threshold"
          fixed_discount = coupon.discount_fixed || 0
          calculation_details << "Fixed Discount: #{fixed_discount}"
          
        when "percentage_discount_per_product"
          discount_percentage = coupon.discount_percentage_decimal || 0
          qualifying_products = coupon.products.pluck(:id)
          calculation_details << "Discount Percentage: #{discount_percentage}%"
          calculation_details << "Qualifying Products: #{qualifying_products.join(', ')}"
          
          qualifying_items = cart.cart_items.where(product_id: qualifying_products)
          total_qualifying_discount = 0
          qualifying_items.each do |item|
            item_discount = item.line_total(self.user) * (discount_percentage / 100)
            total_qualifying_discount += item_discount
            calculation_details << "- #{item.product.name}: #{item.line_total(self.user)} × #{discount_percentage}% = #{item_discount}"
          end
          calculation_details << "Total Product-Specific Discount: #{total_qualifying_discount}"
        end
        
        calculation_details << "Applied Discount Amount: #{self.discount_amount}"
        calculation_details << "Free Shipping: #{coupon.free_shipping? ? 'Yes' : 'No'}"
        calculation_details << ""
        true
      rescue => e
        calculation_details << "ERROR in coupon discount calculation: #{e.message}"
        calculation_details << ""
        Rails.logger.error "Order #{self.id} - Coupon discount calculation error: #{e.message}"
        Rails.logger.error e.backtrace.join("\n")
        false
      end
    end

    # When an unpaid order is cancelled (stage transitions to stage_void), give
    # back anything that was "spent" up-front at order creation:
    #   * redeemed loyalty points → void the original PointsTransaction and
    #     create a counter "void" transaction so `recalculate_points` restores
    #     the user's balance (mirrors Backoffice::UsersController#void_points).
    #   * applied coupon → decrement `coupon.current_uses` so single-use codes
    #     can be used again.
    # Skipped for paid orders: their refund flow is separate (Culqi/refund
    # invoice) and outside this hook's responsibility.
    # Idempotent: only fires on the first non-void → stage_void transition.
    def revert_unpaid_cancellation_credits
      return unless self.stage_void?
      return unless self.payment_status == 'unpaid'

      prior_stage, _new_stage = self.saved_change_to_stage
      return if prior_stage == 'stage_void'

      ActiveRecord::Base.transaction do
        if self.points_redeemed_amount.to_i > 0
          original = ::PointsTransaction.where(
            user_id: self.user_id,
            tx_id: self.id,
            tx_type: 'redemption',
            status: 'active'
          ).first
          if original
            original.update!(status: 'inactive')
            ::PointsTransaction.create!(
              user_id: self.user_id,
              points: -original.points, # `original.points` is negative; this is positive
              tx_type: 'void',
              tx_id: self.id
            )
          end
        end

        coupon = self.coupon
        if coupon && coupon.current_uses.to_i > 0
          coupon.update!(current_uses: coupon.current_uses - 1)
        end
      end
    rescue => e
      Rails.logger.error "Order #{self.id} - revert_unpaid_cancellation_credits error: #{e.message}"
      Rails.logger.error e.backtrace.join("\n")
    end
  end
end
