class CreateEinvoiceWorker
  include Sidekiq::Worker

  def perform(order)
    @order = Ecommerce::Order.find(order)
    @order.generate_einvoice
    @order.reload
    if @order.whatsapp? && @order.efact_invoice_url.present?
      Ecommerce::Shopping::Events.emit("invoice.ready", order: @order)
    end
  end
end
