// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.wide.create({ data: {} });
  await prisma.wide.findMany();
  await prisma.narrow.create({ data: {} });
  await prisma.narrow.findMany();
}
