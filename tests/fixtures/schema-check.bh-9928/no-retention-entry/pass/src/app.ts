// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.jobRun.create({ data: {} });
  await prisma.jobRun.findMany();
  await prisma.emailEvent.create({ data: {} });
  await prisma.emailEvent.findMany();
  await prisma.runbook.create({ data: {} });
  await prisma.runbook.findMany();
}
