// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.auditLog.create({ data: {} });
  await prisma.auditLog.findMany();
  await prisma.invoiceAudit.create({ data: {} });
  await prisma.invoiceAudit.findMany();
}
