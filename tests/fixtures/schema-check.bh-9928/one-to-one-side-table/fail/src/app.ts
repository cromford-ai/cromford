// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.user.create({ data: {} });
  await prisma.user.findMany();
  await prisma.userExtra.create({ data: {} });
  await prisma.userExtra.findMany();
}
