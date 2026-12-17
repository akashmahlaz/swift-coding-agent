//
//  ContentView.swift
//  agent
//

import Foundation
import SwiftData
import SwiftUI

struct ContentView: View {
    @Environment(\.modelContext) private var modelContext
    @Environment(AgentRuntime.self) private var runtime
    @Query(sort: \AgentThread.updatedAt, order: .reverse) private var threads: [AgentThread]

    @State private var selectedThread: AgentThread?
    @State private var searchText: String = ""
    @State private var draftText: String = ""

    var body: some View {
        NavigationSplitView {
            ThreadSidebarView(
                threads: threads,
                selectedThread: $selectedThread,
                searchText: $searchText,
                onNewThread: createNewThread,
                onDeleteThread: deleteThread
            )
        } detail: {
            if let thread = activeThread {
                ZStack(alignment: .bottom) {
                    ConversationCanvasView(
                        thread: thread,
                        runtime: runtime,
                        onStarterPrompt: { starter in
                            runtime.send(prompt: starter, in: thread, modelContext: modelContext)
                        }
                    )

                    FloatingCommandDock(
                        draftText: $draftText,
                        selectedProfile: Binding(
                            get: { thread.profile },
                            set: { newValue in
                                thread.profile = newValue
                                runtime.resetSession(for: thread.id)
                            }
                        ),
                        runtime: runtime,
                        onSend: {
                            let text = draftText
                            draftText = ""
                            runtime.send(prompt: text, in: thread, modelContext: modelContext)
                        },
                        onStop: {
                            runtime.stopGenerating()
                        }
                    )
                }
                .navigationTitle("")
            } else {
                ContentUnavailableView {
                    Label("Start a Conversation", systemImage: "apple.logo")
                } description: {
                    Text("Create a thread to work with your native macOS 27 AI agent.")
                } actions: {
                    Button("New Conversation", action: createNewThread)
                        .buttonStyle(.glassProminent)
                        .buttonBorderShape(.capsule)
                }
                .navigationTitle("")
            }
        }
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button(action: createNewThread) {
                    Label("New Conversation", systemImage: "square.and.pencil")
                }
                .keyboardShortcut("n", modifiers: [.command])
            }
        }
        .onAppear {
            ensureInitialThread()
        }
        .onChange(of: threads.count) { _, _ in
            if selectedThread == nil {
                selectedThread = threads.first
            }
        }
    }

    private var activeThread: AgentThread? {
        selectedThread ?? threads.first
    }

    private func ensureInitialThread() {
        if let first = threads.first {
            if selectedThread == nil {
                selectedThread = first
            }
        } else {
            createNewThread()
        }
    }

    private func createNewThread() {
        withAnimation(.snappy) {
            let newThread = AgentThread()
            modelContext.insert(newThread)
            selectedThread = newThread
        }
    }

    private func deleteThread(_ thread: AgentThread) {
        withAnimation(.snappy) {
            runtime.resetSession(for: thread.id)
            if selectedThread?.id == thread.id {
                selectedThread = threads.first { $0.id != thread.id }
            }
            modelContext.delete(thread)
        }
    }
}

#Preview {
    ContentView()
        .environment(AgentRuntime())
        .modelContainer(for: [AgentThread.self, AgentMessage.self, ToolExecutionEvent.self], inMemory: true)
}
