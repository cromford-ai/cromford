// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.invoice.create({ data: {} });
  await prisma.invoice.findMany();
  await prisma.invoiceAudit.create({ data: {} });
  await prisma.invoiceAudit.findMany();
}
