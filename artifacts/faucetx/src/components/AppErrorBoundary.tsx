import { Component, type ErrorInfo, type ReactNode } from 'react';

interface AppErrorBoundaryProps {
  children: ReactNode;
  fallback?: ReactNode;
}

interface AppErrorBoundaryState {
  hasError: boolean;
}

export class AppErrorBoundary extends Component<
  AppErrorBoundaryProps,
  AppErrorBoundaryState
> {
  state: AppErrorBoundaryState = { hasError: false };

  static getDerivedStateFromError(): AppErrorBoundaryState {
    return { hasError: true };
  }

  componentDidCatch(error: Error, info: ErrorInfo) {
    console.error('Uncaught error while rendering FaucetX:', error, info.componentStack);
  }

  render() {
    if (this.state.hasError) {
      return (
        <main className="flex min-h-screen min-h-[100dvh] flex-col items-center justify-center gap-4 bg-ink px-6 text-center text-white">
          {this.props.fallback ?? (
            <>
              <h1 className="text-xl font-bold">FaucetX couldn’t start</h1>
              <p className="max-w-sm text-sm text-white/65">
                Something went wrong while loading the app. Please reload and try again.
              </p>
              <button
                type="button"
                onClick={() => window.location.reload()}
                className="rounded-xl bg-btn px-6 py-3 font-bold text-white"
              >
                Reload app
              </button>
            </>
          )}
        </main>
      );
    }

    return this.props.children;
  }
}
