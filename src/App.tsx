import { Component } from "react";
import type { ErrorInfo, ReactNode } from "react";
import { BrowserRouter, Navigate, Route, Routes, useLocation } from "react-router-dom";
import { AlertTriangle, LoaderCircle, RotateCcw } from "lucide-react";
import { ToastProvider } from "./components/Toast";
import GlobalErrorReporter from "./components/GlobalErrorReporter";
import TooltipLayer from "./components/TooltipLayer";
import { InvoiceDataProvider, useInvoiceData } from "./context/InvoiceDataContext";
import Layout from "./components/Layout";
import RequireAuth from "./guards/RequireAuth";
import { AdminGate } from "./guards/AdminGate";
import LoginPage from "./pages/Login";
import Dashboard from "./pages/Dashboard";
import Invoices from "./pages/Invoices";
import InvoiceBuilder from "./pages/InvoiceBuilder";
import Clients from "./pages/Clients";
import Settings from "./pages/Settings";
import PublicInvoice from "./pages/PublicInvoice";
import ProposalDashboard from "./pages/ProposalDashboard";
import ProposalBuilder from "./pages/ProposalBuilder";
import ClientProposal from "./pages/ClientProposal";
import AdminUsers from "./pages/admin/Users";
import AdminCompanies from "./pages/admin/Companies";

function FullScreenLoading() {
  return (
    <div className="flex min-h-screen flex-col items-center justify-center gap-3 bg-slate-100">
      <LoaderCircle className="h-8 w-8 animate-spin text-blue-600" />
      <p className="text-sm font-medium text-slate-500">Loading BillFolio…</p>
    </div>
  );
}

function AppRoutes() {
  const { authLoading } = useInvoiceData();
  const { pathname } = useLocation();
  // Public document links must render instantly — no auth-loading gate, no login.
  const isPublicPath = pathname.startsWith("/i/") || pathname.startsWith("/p/");
  if (authLoading && !isPublicPath) return <FullScreenLoading />;

  return (
    <Routes>
      <Route path="/i/:id" element={<PublicInvoice />} />
      <Route path="/p/:token" element={<ClientProposal />} />
      <Route path="/login" element={<LoginPage />} />

      <Route
        element={
          <RequireAuth>
            <Layout />
          </RequireAuth>
        }
      >
        <Route path="/" element={<Dashboard />} />
        <Route path="/invoices" element={<Invoices />} />
        <Route path="/invoices/new" element={<InvoiceBuilder />} />
        <Route path="/invoices/:id" element={<InvoiceBuilder />} />
        <Route path="/clients" element={<Clients />} />
        <Route path="/settings" element={<Settings />} />
        <Route path="/proposals" element={<ProposalDashboard />} />
        <Route path="/proposals/new" element={<ProposalBuilder />} />
        <Route path="/proposals/:id/edit" element={<ProposalBuilder />} />

        <Route
          path="/admin/users"
          element={
            <AdminGate>
              <AdminUsers />
            </AdminGate>
          }
        />
        <Route
          path="/admin/companies"
          element={
            <AdminGate>
              <AdminCompanies />
            </AdminGate>
          }
        />

        <Route path="*" element={<Navigate to="/" replace />} />
      </Route>
    </Routes>
  );
}

class AppErrorBoundary extends Component<{ children: ReactNode }, { error: Error | null }> {
  state: { error: Error | null } = { error: null };

  static getDerivedStateFromError(error: Error) {
    return { error };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error("BillFolio render crashed:", error, info.componentStack);
  }

  render() {
    if (this.state.error) {
      return (
        <div className="flex min-h-screen flex-col items-center justify-center gap-4 bg-slate-100 px-6 text-center">
          <span className="flex h-12 w-12 items-center justify-center rounded-full bg-rose-100">
            <AlertTriangle className="h-6 w-6 text-rose-600" />
          </span>
          <div>
            <h1 className="text-lg font-extrabold tracking-tight text-slate-900">Something went wrong</h1>
            <p className="mx-auto mt-1 max-w-md text-sm text-slate-500">
              We hit an unexpected error while rendering this page. Reload to try again — if it keeps
              happening, the message below will help your admin fix it.
            </p>
          </div>
          <button
            type="button"
            onClick={() => window.location.reload()}
            className="inline-flex cursor-pointer items-center gap-2 rounded-xl bg-blue-600 px-4 py-2.5 text-sm font-semibold text-white shadow-clay-primary transition-all duration-300 ease-out hover:bg-blue-700 active:scale-[0.97]"
          >
            <RotateCcw className="h-4 w-4" />
            Reload page
          </button>
          <details className="mt-2 w-full max-w-md rounded-2xl bg-white p-3 text-left shadow-clay-card">
            <summary className="cursor-pointer text-xs font-semibold text-slate-500">Error details</summary>
            <pre className="mt-2 overflow-x-auto whitespace-pre-wrap break-all font-mono text-xs text-rose-600">
              {this.state.error.message}
            </pre>
          </details>
        </div>
      );
    }
    return this.props.children;
  }
}

export default function App() {
  return (
    <BrowserRouter>
      <AppErrorBoundary>
        <ToastProvider>
          <InvoiceDataProvider>
            <AppRoutes />
            <GlobalErrorReporter />
            <TooltipLayer />
          </InvoiceDataProvider>
        </ToastProvider>
      </AppErrorBoundary>
    </BrowserRouter>
  );
}