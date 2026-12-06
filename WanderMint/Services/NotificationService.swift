import Foundation
import UIKit
import UserNotifications
#if canImport(Firebase)
import Firebase
#endif
#if canImport(FirebaseAuth)
import FirebaseAuth
#endif
#if canImport(FirebaseFirestore)
import FirebaseFirestore
#endif
#if canImport(FirebaseMessaging)
import FirebaseMessaging
#endif

@MainActor
class NotificationService: NSObject, ObservableObject {
    static let shared = NotificationService()
    
    #if canImport(FirebaseFirestore)
    private let db = Firestore.firestore()
    private var tripListeners: [String: ListenerRegistration] = [:]
    private var conversationListeners: [String: ListenerRegistration] = [:]
    #endif
    private let center = UNUserNotificationCenter.current()
    
    @Published var hasNotificationPermission = false
    @Published var pendingTripId: String? = nil // For deep linking
    private var currentFCMToken: String?
    /// Optional override for unit tests to avoid UNUserNotificationCenter XPC deadlocks on simulator clones.
    var permissionStatusProvider: (() async -> UNAuthorizationStatus)? = nil
    
    private override init() {
        super.init()
        center.delegate = self
    }
    
    // MARK: - Permission Management & APNs/FCM Registration
    
    func requestPermission() async {
        do {
            let granted = try await center.requestAuthorization(options: [.alert, .sound, .badge])
            await MainActor.run {
                hasNotificationPermission = granted
                if granted {
                    UIApplication.shared.registerForRemoteNotifications()
                }
            }
            if granted {
                await syncCurrentFCMToken()
            }
        } catch {
            await MainActor.run {
                hasNotificationPermission = false
            }
        }
    }
    
    func checkPermissionStatus() async {
        let status: UNAuthorizationStatus
        if let provider = permissionStatusProvider {
            status = await provider()
        } else {
            let settings = await center.notificationSettings()
            status = settings.authorizationStatus
        }
        let authorized = status == .authorized || status == .provisional
        await MainActor.run {
            hasNotificationPermission = authorized
            if authorized {
                UIApplication.shared.registerForRemoteNotifications()
            }
        }
    }
    
    /// Persists the device's FCM registration token on the authenticated user's Firestore document.
    func saveFCMToken(_ token: String) async {
        currentFCMToken = token
        #if canImport(FirebaseAuth) && canImport(FirebaseFirestore)
        guard let uid = Auth.auth().currentUser?.uid else { return }
        let enabled = UserDefaults.standard.object(forKey: "notif_trip_updates") as? Bool ?? true
        do {
            try await db.collection("users").document(uid).setData([
                "fcmTokens": FieldValue.arrayUnion([token]),
                "pushNotificationsEnabled": enabled,
                "fcmTokenUpdatedAt": FieldValue.serverTimestamp()
            ], merge: true)
        } catch {
            Logger.warning("Failed to save FCM token: \(error.localizedDescription)", category: Logger.data)
        }
        #endif
    }
    
    /// Fetches and persists the active FCM token after login.
    func syncCurrentFCMToken() async {
        #if canImport(FirebaseMessaging)
        do {
            let token = try await Messaging.messaging().token()
            if !token.isEmpty {
                await saveFCMToken(token)
            }
        } catch {
            // Token may not be ready yet on Simulator or before APNs registration completes
        }
        #endif
    }
    
    /// Syncs the user's push notification toggle preference to Firestore so backend triggers respect it.
    func updatePushPreference(enabled: Bool) async {
        #if canImport(FirebaseAuth) && canImport(FirebaseFirestore)
        guard let uid = Auth.auth().currentUser?.uid else { return }
        do {
            try await db.collection("users").document(uid).setData([
                "pushNotificationsEnabled": enabled
            ], merge: true)
        } catch {
            Logger.warning("Failed to update push preference: \(error.localizedDescription)", category: Logger.data)
        }
        #endif
    }
    
    /// Removes this device's FCM token from Firestore before signing out so notifications stop immediately.
    func removeFCMTokenOnSignOut() async {
        #if canImport(FirebaseAuth) && canImport(FirebaseFirestore)
        guard let uid = Auth.auth().currentUser?.uid,
              let token = currentFCMToken, !token.isEmpty else { return }
        do {
            try await db.collection("users").document(uid).updateData([
                "fcmTokens": FieldValue.arrayRemove([token])
            ])
        } catch {
            // Non-fatal on sign out
        }
        #endif
    }
    
    // MARK: - Setup and Teardown
    
    func startListening() async {
        #if canImport(FirebaseAuth)
        guard let user = Auth.auth().currentUser else { return }
        #else
        return // No Firebase auth available
        #endif
        
        await checkPermissionStatus()
        
        if !hasNotificationPermission {
            await requestPermission()
        } else {
            await syncCurrentFCMToken()
        }
        
        #if canImport(FirebaseFirestore)
        // Start listening to user's trips for status changes
        await startListeningToTripUpdates(userId: user.uid)
        
        // Start listening to conversations for new admin messages
        await startListeningToConversationUpdates(userId: user.uid)
        #endif
    }
    
    func stopListening() {
        #if canImport(FirebaseFirestore)
        // Remove all listeners
        for listener in tripListeners.values {
            listener.remove()
        }
        tripListeners.removeAll()
        
        for listener in conversationListeners.values {
            listener.remove()
        }
        conversationListeners.removeAll()
        #endif
    }
    
    // MARK: - Trip Status Notifications
    
    #if canImport(FirebaseFirestore)
    private func startListeningToTripUpdates(userId: String) async {
        let tripsQuery = db.collection("trips")
            .whereField("userId", isEqualTo: userId)
        
        let listener = tripsQuery.addSnapshotListener { [weak self] snapshot, error in
            guard let self = self, let snapshot = snapshot else { return }
            
            Task { @MainActor in
                await self.handleTripUpdates(snapshot: snapshot)
            }
        }
        
        tripListeners["userTrips"] = listener
    }
    
    private func handleTripUpdates(snapshot: QuerySnapshot) async {
        for change in snapshot.documentChanges {
            if change.type == .modified {
                await handleTripStatusChange(documentData: change.document.data(), tripId: change.document.documentID)
            }
        }
    }
    
    private func handleTripStatusChange(documentData: [String: Any], tripId: String) async {
        guard let statusString = documentData["status"] as? String else { return }
        
        // Only notify when trip becomes "completed" (Itinerary Ready)
        if statusString == "completed" {
            let destination = extractDestination(from: documentData)
            await sendTripReadyNotification(tripId: tripId, destination: destination)
        }
        
        // Check for itinerary updates by comparing updatedAt timestamp
        await checkForItineraryUpdate(documentData: documentData, tripId: tripId)
    }
    
    private func checkForItineraryUpdate(documentData: [String: Any], tripId: String) async {
        // Check if trip has a recommendation/itinerary and was recently updated
        guard let updatedAt = documentData["updatedAt"] as? AppTimestamp,
              let statusString = documentData["status"] as? String,
              statusString == "completed" else { return }
        
        // Check if update was recent (within last 5 minutes)
        let fiveMinutesAgo = Date().addingTimeInterval(-300)
        guard updatedAt.dateValue() > fiveMinutesAgo else { return }
        
        // Check if trip has recommendation data
        if documentData["recommendation"] != nil || documentData["destinationRecommendation"] != nil {
            let destination = extractDestination(from: documentData)
            await sendItineraryUpdatedNotification(tripId: tripId, destination: destination)
        }
    }
    
    private func extractDestination(from data: [String: Any]) -> String {
        if let destinations = data["destinations"] as? [String], !destinations.isEmpty {
            return destinations.joined(separator: ", ")
        } else if let destination = data["destination"] as? String {
            return destination
        }
        return "Your Trip"
    }
    
    // MARK: - Conversation Notifications
    
    private func startListeningToConversationUpdates(userId: String) async {
        let conversationsQuery = db.collection("tripConversations")
            .whereField("userId", isEqualTo: userId)
        
        let listener = conversationsQuery.addSnapshotListener { [weak self] snapshot, error in
            guard let self = self, let snapshot = snapshot else { return }
            
            Task { @MainActor in
                await self.handleConversationUpdates(snapshot: snapshot, userId: userId)
            }
        }
        
        conversationListeners["userConversations"] = listener
    }
    
    private func handleConversationUpdates(snapshot: QuerySnapshot, userId: String) async {
        for change in snapshot.documentChanges {
            if change.type == .modified {
                let conversationId = change.document.documentID
                let data = change.document.data()
                
                // Check if there are new unread admin messages
                if let unreadUserCount = data["unreadUserCount"] as? Int, unreadUserCount > 0 {
                    await checkForNewAdminMessages(conversationId: conversationId, userId: userId)
                }
            }
        }
    }
    
    private func checkForNewAdminMessages(conversationId: String, userId: String) async {
        do {
            // Get the most recent admin message
            let messagesSnapshot = try await db.collection("tripConversations")
                .document(conversationId)
                .collection("messages")
                .whereField("senderType", isEqualTo: "admin")
                .whereField("isRead", isEqualTo: false)
                .order(by: "timestamp", descending: true)
                .limit(to: 1)
                .getDocuments()
            
            if let latestMessage = messagesSnapshot.documents.first {
                let messageData = latestMessage.data()
                let content = messageData["content"] as? String ?? "New message"
                let tripId = try await getTripIdForConversation(conversationId: conversationId)
                
                await sendAdminMessageNotification(
                    conversationId: conversationId,
                    tripId: tripId,
                    messageContent: content
                )
            }
        } catch {
            // Silently handle errors to avoid disrupting app flow
        }
    }
    
    private func getTripIdForConversation(conversationId: String) async throws -> String {
        let doc = try await db.collection("tripConversations").document(conversationId).getDocument()
        return doc.data()?["tripId"] as? String ?? ""
    }
    
    // MARK: - Notification Sending
    
    private func sendTripReadyNotification(tripId: String, destination: String) async {
        guard hasNotificationPermission else { return }
        
        let content = UNMutableNotificationContent()
        content.title = "Itinerary Ready!"
        content.body = "Your \(destination) itinerary is ready to view"
        content.sound = .default
        content.userInfo = [
            "type": "trip_ready",
            "tripId": tripId,
            "action": "open_trip"
        ]
        
        let request = UNNotificationRequest(
            identifier: "trip_ready_\(tripId)_\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil // Immediate delivery
        )
        
        do {
            try await center.add(request)
        } catch {
            // Silently handle notification delivery errors
        }
    }
    
    private func sendAdminMessageNotification(conversationId: String, tripId: String, messageContent: String) async {
        guard hasNotificationPermission else { return }
        
        let preview = String(messageContent.prefix(100))
        
        let content = UNMutableNotificationContent()
        content.title = "New Message"
        content.body = preview
        content.sound = .default
        content.userInfo = [
            "type": "admin_message",
            "conversationId": conversationId,
            "tripId": tripId,
            "action": "open_conversation"
        ]
        
        let request = UNNotificationRequest(
            identifier: "admin_message_\(conversationId)_\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil // Immediate delivery
        )
        
        do {
            try await center.add(request)
        } catch {
            // Silently handle notification delivery errors
        }
    }
    
    private func sendItineraryUpdatedNotification(tripId: String, destination: String) async {
        guard hasNotificationPermission else { return }
        
        let content = UNMutableNotificationContent()
        content.title = "Itinerary Updated"
        content.body = "Your \(destination) itinerary has been updated with new details"
        content.sound = .default
        content.userInfo = [
            "type": "itinerary_updated",
            "tripId": tripId,
            "action": "open_trip"
        ]
        
        let request = UNNotificationRequest(
            identifier: "itinerary_updated_\(tripId)_\(Date().timeIntervalSince1970)",
            content: content,
            trigger: nil // Immediate delivery
        )
        
        do {
            try await center.add(request)
        } catch {
            // Silently handle notification delivery errors
        }
    }
    
    // MARK: - Deep Linking Support
    
    func handleNotificationTap(userInfo: [AnyHashable: Any]) {
        guard let actionType = userInfo["action"] as? String else { return }
        
        switch actionType {
        case "open_trip":
            if let tripId = userInfo["tripId"] as? String {
                pendingTripId = tripId
            }
        case "open_conversation":
            if let tripId = userInfo["tripId"] as? String {
                pendingTripId = tripId
                // Could also store conversationId for direct navigation to conversation
            }
        default:
            break
        }
    }
    #endif
    
    func clearPendingNavigation() {
        pendingTripId = nil
    }
}

// MARK: - UNUserNotificationCenterDelegate

extension NotificationService: UNUserNotificationCenterDelegate {
    
    // Handle notification when app is in foreground
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        willPresent notification: UNNotification,
        withCompletionHandler completionHandler: @escaping (UNNotificationPresentationOptions) -> Void
    ) {
        // Show notification even when app is in foreground
        completionHandler([.banner, .sound])
    }
    
    // Handle notification tap
    nonisolated func userNotificationCenter(
        _ center: UNUserNotificationCenter,
        didReceive response: UNNotificationResponse,
        withCompletionHandler completionHandler: @escaping () -> Void
    ) {
        Task { @MainActor in
            handleNotificationTap(userInfo: response.notification.request.content.userInfo)
        }
        completionHandler()
    }
}