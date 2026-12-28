import type { Metadata } from "next";
import { Inter } from "next/font/google";
import "./globals.css";
import Sidebar from "@/components/Sidebar";
import CallAlert from "@/components/CallAlert";
import ReadyToScheduleAlert from "@/components/ReadyToScheduleAlert";
import TransferShortfallAlert from "@/components/TransferShortfallAlert";
import DomGuard from "@/components/DomGuard";

const inter = Inter({
  subsets: ["latin"],
  variable: "--font-inter",
  display: "swap",
});

export const metadata: Metadata = {
  title: "PillowTop POS",
  description: "Sleep Journey Workspace",
};

export default function RootLayout({
  children,
}: Readonly<{
  children: React.ReactNode;
}>) {
  return (
    <html lang="en" className={inter.variable}>
      <body className="min-h-screen">
        <Sidebar>{children}</Sidebar>
        <CallAlert />
        <ReadyToScheduleAlert />
        <TransferShortfallAlert />
        <DomGuard />
      </body>
    </html>
  );
}
