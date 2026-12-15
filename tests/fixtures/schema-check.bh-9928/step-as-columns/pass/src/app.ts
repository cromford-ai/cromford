// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.lead.create({ data: {} });
  await prisma.lead.findMany();
  await prisma.emailLog.create({ data: {} });
  await prisma.emailLog.findMany();
}
