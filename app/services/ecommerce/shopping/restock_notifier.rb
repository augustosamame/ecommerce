module Ecommerce
  module Shopping
    # Sends a restock reminder to the customer's WhatsApp through the CRM
    # shopper (event restock.due), when they opted in and haven't had one in
    # the last week. One message covers every product due within the next few
    # days, so a customer never gets several reminders in a row.
    #
    # Returns true when the reminder is covered by a WhatsApp message (now or
    # by an earlier one in the same batch).
    class RestockNotifier
      BATCH_WINDOW = 3.days

      def self.call(reminder)
        new(reminder).call
      end

      def initialize(reminder)
        @reminder = reminder
        @user = reminder.user
      end

      def call
        return true if @reminder.whatsapp_sent_at.present?
        return false unless Events.enabled?
        contact = Ecommerce::WhatsappContact.find_by(user_id: @user.id)
        return false unless contact&.restock_allowed_now?

        due = Ecommerce::RestockReminder.pending.where(user_id: @user.id, whatsapp_sent_at: nil)
          .where("fires_at <= ?", BATCH_WINDOW.from_now).includes(:product).order(:fires_at)
        due = due.select { |r| available?(r.product) }
        return false if due.empty? || due.none? { |r| r.id == @reminder.id }

        Events.emit_restock(contact: contact, user: @user, reminders: due)
        now = Time.current
        Ecommerce::RestockReminder.where(id: due.map(&:id)).update_all(whatsapp_sent_at: now, updated_at: now)
        contact.update!(restock_last_sent_at: now)
        true
      end

      private

      def available?(product)
        product && product.status.to_s == "active" && (!product.stockable || product.total_quantity.to_i > 0)
      end
    end
  end
end
