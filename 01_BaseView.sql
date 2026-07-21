/* =============================================================================
   Joins assignment_history to bookings and returns one row per assignment
   with booking outcome flags used by the agent ranking procedure.
   ============================================================================= */

USE AmeriSaveAssessment;
GO

IF OBJECT_ID('dbo.vwAgentAssignmentOutcomes', 'V') IS NOT NULL
    DROP VIEW dbo.vwAgentAssignmentOutcomes;
GO

CREATE VIEW dbo.vwAgentAssignmentOutcomes AS
SELECT
    ah.AssignmentID,
    ah.AgentID,
    ah.CommunicationMethod,
    ah.LeadSource,
    ah.AssignedDateTime,
    b.Destination,
    b.LaunchLocation,
    b.BookingStatus,
    b.TotalRevenue,
    CASE WHEN b.BookingStatus = 'Confirmed' THEN 1 ELSE 0 END AS IsConfirmed,
    CASE WHEN b.BookingStatus = 'Cancelled' THEN 1 ELSE 0 END AS IsCancelled,
    CASE WHEN b.BookingStatus = 'Pending'   THEN 1 ELSE 0 END AS IsPending
FROM dbo.assignment_history ah
LEFT JOIN dbo.bookings b ON b.AssignmentID = ah.AssignmentID;
GO
