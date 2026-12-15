// fixture code (BH-9928): every model is written and read once.
import { prisma } from "./db";

export async function touchAll() {
  await prisma.a.create({ data: {} });
  await prisma.a.findMany();
  await prisma.b.create({ data: {} });
  await prisma.b.findMany();
  await prisma.c.create({ data: {} });
  await prisma.c.findMany();
  await prisma.d.create({ data: {} });
  await prisma.d.findMany();
  await prisma.e.create({ data: {} });
  await prisma.e.findMany();
  await prisma.f.create({ data: {} });
  await prisma.f.findMany();
  await prisma.g.create({ data: {} });
  await prisma.g.findMany();
}
