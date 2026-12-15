// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.step2.create({ data: {} });
  await prisma.step2.findMany();
  await prisma.oauth2Token.create({ data: {} });
  await prisma.oauth2Token.findMany();
  await prisma.extension.create({ data: {} });
  await prisma.extension.findMany();
  await prisma.next.create({ data: {} });
  await prisma.next.findMany();
}
