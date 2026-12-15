// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.order.create({ data: {} });
  await prisma.order.findMany();
  await prisma.invoice.create({ data: {} });
  await prisma.invoice.findMany();
  await prisma.payment.create({ data: {} });
  await prisma.payment.findMany();
}
