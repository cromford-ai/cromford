// fixture code (BH-9928): OrderItem is written by a nested create and read by include
import { prisma } from "./db";

export async function f() {
  await prisma.order.create({
    data: { items: { create: [{}] } },
  });
  return prisma.order.findMany({ include: { items: true } });
}
