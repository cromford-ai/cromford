// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.setting.create({ data: {} });
  await prisma.setting.findMany();
  await prisma.featureSettings.create({ data: {} });
  await prisma.featureSettings.findMany();
}
