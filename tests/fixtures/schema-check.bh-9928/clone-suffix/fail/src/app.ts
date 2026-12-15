// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.invoice.create({ data: {} });
  await prisma.invoice.findMany();
  await prisma.invoiceV2.create({ data: {} });
  await prisma.invoiceV2.findMany();
  await prisma.user.create({ data: {} });
  await prisma.user.findMany();
  await prisma.userNew.create({ data: {} });
  await prisma.userNew.findMany();
}
