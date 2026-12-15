// fixture code (BH-9928)
import { prisma } from "./db";

export async function f() {
  await prisma.onlyCreated.create({ data: {} });
  return prisma.onlyRead.findMany();
}
