class CreateEinvoiceWorker
  include Sidekiq::Worker

  def perform(order)
    @order = Ecommerce::Order.find(order)
    @order.generate_einvoice
    @order.reload
    # A cancelled order's run issues a credit note, not a new receipt: the
    # customer already has the boleta/factura, so the CRM isn't told again.
    if @order.whatsapp? && @order.efact_invoice_url.present? && @order.stage != "stage_void" && @order.status != "void"
      Ecommerce::Shopping::Events.emit("invoice.ready", order: @order)
    end
  end
end
