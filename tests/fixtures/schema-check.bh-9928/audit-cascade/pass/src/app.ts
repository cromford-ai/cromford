// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.user.create({ data: {} });
  await prisma.user.findMany();
  await prisma.customer.create({ data: {} });
  await prisma.customer.findMany();
  await prisma.auditLog.create({ data: {} });
  await prisma.auditLog.findMany();
  await prisma.order.create({ data: {} });
  await prisma.order.findMany();
}
