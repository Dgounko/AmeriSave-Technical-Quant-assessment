/* =============================================================================
   Stored Procedure: dbo.spGet_TravelAgentRanking
   
   Validates customer inputs, executes the ranking engine
   (dbo.spCalculateAgentRanking), and returns the final ranked results.ter.
   ============================================================================= */

USE AmeriSaveAssessment;
GO

IF OBJECT_ID('dbo.spGet_TravelAgentRanking', 'P') IS NOT NULL
    DROP PROCEDURE dbo.spGet_TravelAgentRanking;
GO

CREATE PROCEDURE dbo.spGet_TravelAgentRanking
    @CustomerName        NVARCHAR(100) = NULL,
    @CommunicationMethod NVARCHAR(50)  = NULL,
    @LeadSource          NVARCHAR(50)  = NULL,
    @Destination         NVARCHAR(50)  = NULL,
    @LaunchLocation      NVARCHAR(50)  = NULL
AS
BEGIN
    SET NOCOUNT ON;

    ---------------------------------------------------------------------------
    -- Input validation (wrapper owns the public contract)
    ---------------------------------------------------------------------------
    IF NULLIF(LTRIM(RTRIM(@CustomerName)), '') IS NULL
    BEGIN
        RAISERROR('CustomerName is required to return suggested Agent.', 16, 1);
        RETURN;
    END;

    ---------------------------------------------------------------------------
    -- Delegate to the ranking engine and return its result set as-is.
    -- The engine already returns the fully ranked output with every component
    -- score (raw + normalized) for transparency during development.
    ---------------------------------------------------------------------------
    EXEC dbo.spCalculateAgentRanking
        @CustomerName        = @CustomerName,
        @CommunicationMethod = @CommunicationMethod,
        @LeadSource          = @LeadSource,
        @Destination         = @Destination,
        @LaunchLocation      = @LaunchLocation;
END;
GO
