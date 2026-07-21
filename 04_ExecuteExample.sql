/* =============================================================================
   SSMS / sqlcmd execution example
   
   Run this after BUILD_DEV.sql (or 01/02/03) has been executed.
   It calls the production wrapper dbo.spGet_TravelAgentRanking with a full
   customer profile and returns the stack-ranked agent list.
   ============================================================================= */

USE AmeriSaveAssessment;
GO

EXEC dbo.spGet_TravelAgentRanking
    @CustomerName        = 'Rowan Scott',
    @CommunicationMethod = 'Phone Call',
    @LeadSource          = 'Organic',
    @Destination         = 'Mars',
    @LaunchLocation      = 'Dallas-Fort Worth Launch Complex';
GO
