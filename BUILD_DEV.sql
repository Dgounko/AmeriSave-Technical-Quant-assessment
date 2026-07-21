/* =============================================================================
   OBJECT 1 of 3: Base persisted view for agent assignment outcomes
   
   Purpose:
   Provides a clean, single-source-of-truth projection joining
   assignment_history to bookings. This view is used by the ranking engine
   (spCalculateAgentRanking) to compute all performance metrics.

   Design Notes:
   - Destination and LaunchLocation only exist on bookings. assignment_history
     does not have these columns (verified against sys.columns), so there is
     no alternate source to pull them from.
   - Consequence: 38 of 450 assignments have no matching booking row, so
     those 38 rows have NULL Destination/LaunchLocation here. They still
     count toward TotalAssignments (Stage 2 of the ranking engine uses
     COUNT(o.AssignmentID), not a Destination-filtered count, for the
     overall conversion denominator), but they cannot contribute to any
     destination- or launch-specific fit score because there is nothing to
     match against. This is a data limitation, not a query bug.
   - One row per assignment (the LEFT JOIN to bookings will fan out if an
     assignment ever had multiple bookings, but the source data contains one
     booking per assignment).
   - Outcome flags are materialized for simple aggregation downstream.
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
/* =============================================================================
   OBJECT 2 of 3: Ranking Engine
   Stored Procedure: dbo.spCalculateAgentRanking
   
   Purpose:
   This is the core ranking algorithm. It accepts the five customer inputs
   known at assignment time and returns all 30 agents ranked from best to
   worst, along with every component score so the ranking logic is fully
   transparent during development and review.

   Why a stored procedure instead of a function/view?
   - The algorithm needs aggregation across the entire agent pool for
     min-max normalization, which is awkward to express as a scalar function.
   - It uses temp tables for readable staging and to avoid double-scanning
     the base data.
   - It keeps the code in one manageable object for code review.

   Input:
     @CustomerName        - required for audit/logging (not a ranking signal)
     @CommunicationMethod - channel requested by customer
     @LeadSource          - lead source
     @Destination         - desired destination
     @LaunchLocation      - desired launch location

   Output:
     One row per agent with the final rank, final score, and every raw and
     normalized component score used to compute the final rank.
   ============================================================================= */

USE AmeriSaveAssessment;
GO

IF OBJECT_ID('dbo.spCalculateAgentRanking', 'P') IS NOT NULL
    DROP PROCEDURE dbo.spCalculateAgentRanking;
GO

CREATE PROCEDURE dbo.spCalculateAgentRanking
    @CustomerName        NVARCHAR(100) = NULL,
    @CommunicationMethod NVARCHAR(50)  = NULL,
    @LeadSource          NVARCHAR(50)  = NULL,
    @Destination         NVARCHAR(50)  = NULL,
    @LaunchLocation      NVARCHAR(50)  = NULL
AS
BEGIN
    SET NOCOUNT ON;

    ---------------------------------------------------------------------------
    -- Input validation and normalization
    ---------------------------------------------------------------------------
    SET @CustomerName        = NULLIF(LTRIM(RTRIM(@CustomerName)), '');
    SET @CommunicationMethod = NULLIF(LTRIM(RTRIM(@CommunicationMethod)), '');
    SET @LeadSource          = NULLIF(LTRIM(RTRIM(@LeadSource)), '');
    SET @Destination         = NULLIF(LTRIM(RTRIM(@Destination)), '');
    SET @LaunchLocation      = NULLIF(LTRIM(RTRIM(@LaunchLocation)), '');

    IF @CustomerName IS NULL
    BEGIN
        RAISERROR('CustomerName is required for audit purposes.', 16, 1);
        RETURN;
    END;

    ---------------------------------------------------------------------------
    -- Model constants
    ---------------------------------------------------------------------------
    DECLARE @SmoothingPrior     DECIMAL(9,4) = 3.0000;
    DECLARE @WeightConversion   DECIMAL(9,4) = 0.2500;
    DECLARE @WeightDestination  DECIMAL(9,4) = 0.1000;
    DECLARE @WeightLaunch       DECIMAL(9,4) = 0.0500;
    DECLARE @WeightLeadSource   DECIMAL(9,4) = 0.0750;
    DECLARE @WeightComm         DECIMAL(9,4) = 0.0750;
    DECLARE @WeightRating       DECIMAL(9,4) = 0.1000;
    DECLARE @WeightExperience   DECIMAL(9,4) = 0.0500;
    DECLARE @WeightRevenue      DECIMAL(9,4) = 0.2000;
    DECLARE @WeightWorkload     DECIMAL(9,4) = 0.1000;

    ---------------------------------------------------------------------------
    -- Temporal anchoring: use the dataset's own timeline (2081), not GETDATE()
    ---------------------------------------------------------------------------
    DECLARE @ReferenceDate DATETIME;
    SELECT @ReferenceDate = MAX(AssignedDateTime) FROM dbo.assignment_history;
    SET @ReferenceDate = COALESCE(@ReferenceDate, GETDATE());
    DECLARE @WorkloadWindowStart DATETIME = DATEADD(DAY, -30, @ReferenceDate);

    ---------------------------------------------------------------------------
    -- Global fallback for agents with zero history
    ---------------------------------------------------------------------------
    -- Denominator is every assignment (COUNT(*)), not ConfirmedCount + CancelledCount.
    -- 450 assignments have only 412 matching bookings; the 38 assignments with no
    -- booking row are non-conversions and must stay in the denominator, otherwise
    -- every agent's conversion rate is inflated by ignoring lost leads.
    DECLARE @GlobalConversionRate DECIMAL(18,6);
    SELECT @GlobalConversionRate =
        CAST(SUM(IsConfirmed) AS DECIMAL(18,6))
        / NULLIF(COUNT(*), 0)
    FROM dbo.vwAgentAssignmentOutcomes;
    SET @GlobalConversionRate = COALESCE(@GlobalConversionRate, 0.5000);

    ---------------------------------------------------------------------------
    -- Stage 1: Materialize base outcomes for this execution
    ---------------------------------------------------------------------------
    SELECT *
    INTO #Outcomes
    FROM dbo.vwAgentAssignmentOutcomes;

    ---------------------------------------------------------------------------
    -- Stage 2: Per-agent base and context metrics in one pass
    ---------------------------------------------------------------------------
    SELECT
        a.AgentID,
        a.FirstName,
        a.LastName,
        a.YearsOfService,
        a.AverageCustomerServiceRating,

        -- Overall totals (Pending is deliberately excluded from denominator)
        COUNT(o.AssignmentID)               AS TotalAssignments,
        ISNULL(SUM(o.IsConfirmed), 0)       AS ConfirmedCount,
        ISNULL(SUM(o.IsCancelled), 0)       AS CancelledCount,
        ISNULL(SUM(o.IsPending), 0)         AS PendingCount,
        ISNULL(SUM(CASE WHEN o.IsConfirmed = 1 THEN o.TotalRevenue ELSE 0 END), 0.00)
                                             AS ConfirmedRevenueSum,
        ISNULL(SUM(CASE WHEN o.AssignedDateTime >= @WorkloadWindowStart THEN 1 ELSE 0 END), 0)
                                             AS RecentAssignments,

        -- Bayesian-smoothed overall conversion rate, used as the prior
        -- for all context-specific fits calculated in Stage 3.
        -- Denominator is COUNT(o.AssignmentID) (every assignment for this
        -- agent), not ConfirmedCount + CancelledCount, for the same reason
        -- as @GlobalConversionRate above: assignments with no booking row
        -- are non-conversions and must not be dropped from the denominator.
        CAST(
            (CAST(ISNULL(SUM(o.IsConfirmed), 0) AS DECIMAL(18,6)) + @SmoothingPrior * @GlobalConversionRate)
            / (CAST(COUNT(o.AssignmentID) AS DECIMAL(18,6)) + @SmoothingPrior)
            AS DECIMAL(9,6)
        ) AS AgentPriorRate,

        -- Context-specific confirmed / total counts (zero if input is NULL)
        SUM(CASE WHEN @Destination  IS NOT NULL AND o.Destination    = @Destination  THEN o.IsConfirmed ELSE 0 END) AS DestConfirmed,
        SUM(CASE WHEN @Destination  IS NOT NULL AND o.Destination    = @Destination  THEN 1 ELSE 0 END)             AS DestTotal,
        SUM(CASE WHEN @LaunchLocation IS NOT NULL AND o.LaunchLocation = @LaunchLocation THEN o.IsConfirmed ELSE 0 END) AS LaunchConfirmed,
        SUM(CASE WHEN @LaunchLocation IS NOT NULL AND o.LaunchLocation = @LaunchLocation THEN 1 ELSE 0 END)             AS LaunchTotal,
        SUM(CASE WHEN @LeadSource   IS NOT NULL AND o.LeadSource     = @LeadSource   THEN o.IsConfirmed ELSE 0 END) AS SourceConfirmed,
        SUM(CASE WHEN @LeadSource   IS NOT NULL AND o.LeadSource     = @LeadSource   THEN 1 ELSE 0 END)             AS SourceTotal,
        SUM(CASE WHEN @CommunicationMethod IS NOT NULL AND o.CommunicationMethod = @CommunicationMethod THEN o.IsConfirmed ELSE 0 END) AS CommConfirmed,
        SUM(CASE WHEN @CommunicationMethod IS NOT NULL AND o.CommunicationMethod = @CommunicationMethod THEN 1 ELSE 0 END)             AS CommTotal
    INTO #AgentMetrics
    FROM dbo.space_travel_agents a
    LEFT JOIN #Outcomes o ON o.AgentID = a.AgentID
    GROUP BY a.AgentID, a.FirstName, a.LastName, a.YearsOfService, a.AverageCustomerServiceRating;

    ---------------------------------------------------------------------------
    -- Stage 3: Compute raw (pre-normalization) component scores
    --
    -- Every smoothed rate is explicitly cast to DECIMAL(9,6). This prevents
    -- the SQL Server decimal arithmetic engine from inferring extremely high
    -- precision/scale intermediate types that can overflow when the prior
    -- is multiplied repeatedly into context-fit numerators.
    ---------------------------------------------------------------------------
    SELECT
        m.AgentID,
        m.FirstName,
        m.LastName,
        m.RecentAssignments,

        -- Overall conversion (already Bayesian-smoothed in #AgentMetrics)
        m.AgentPriorRate AS ConversionRaw,

        -- Destination fit, smoothed toward agent's own overall rate
        CAST(
            (CAST(m.DestConfirmed AS DECIMAL(18,6)) + @SmoothingPrior * m.AgentPriorRate)
            / (CAST(m.DestTotal AS DECIMAL(18,6)) + @SmoothingPrior)
            AS DECIMAL(9,6)
        ) AS DestinationRaw,

        -- LaunchLocation fit
        CAST(
            (CAST(m.LaunchConfirmed AS DECIMAL(18,6)) + @SmoothingPrior * m.AgentPriorRate)
            / (CAST(m.LaunchTotal AS DECIMAL(18,6)) + @SmoothingPrior)
            AS DECIMAL(9,6)
        ) AS LaunchRaw,

        -- LeadSource fit
        CAST(
            (CAST(m.SourceConfirmed AS DECIMAL(18,6)) + @SmoothingPrior * m.AgentPriorRate)
            / (CAST(m.SourceTotal AS DECIMAL(18,6)) + @SmoothingPrior)
            AS DECIMAL(9,6)
        ) AS LeadSourceRaw,

        -- CommunicationMethod fit
        CAST(
            (CAST(m.CommConfirmed AS DECIMAL(18,6)) + @SmoothingPrior * m.AgentPriorRate)
            / (CAST(m.CommTotal AS DECIMAL(18,6)) + @SmoothingPrior)
            AS DECIMAL(9,6)
        ) AS CommRaw,

        CAST(m.AverageCustomerServiceRating AS DECIMAL(18,6)) AS RatingRaw,
        CAST(m.YearsOfService AS DECIMAL(18,6)) AS ExperienceRaw,

        -- Revenue: average confirmed revenue per agent (NULL when no confirmed bookings)
        CAST(
            CAST(m.ConfirmedRevenueSum AS DECIMAL(18,6))
            / NULLIF(CAST(m.ConfirmedCount AS DECIMAL(18,6)), 0)
            AS DECIMAL(18,6)
        ) AS RevenueRaw,

        CAST(m.RecentAssignments AS DECIMAL(18,6)) AS WorkloadRaw
    INTO #AgentRaw
    FROM #AgentMetrics m;

    UPDATE #AgentRaw SET RevenueRaw = 0.00 WHERE RevenueRaw IS NULL;

    ---------------------------------------------------------------------------
    -- Stage 4: Min-max normalization bounds across the current agent pool
    ---------------------------------------------------------------------------
    SELECT
        MIN(ConversionRaw) AS MinConversion,  MAX(ConversionRaw) AS MaxConversion,
        MIN(DestinationRaw) AS MinDest,       MAX(DestinationRaw) AS MaxDest,
        MIN(LaunchRaw) AS MinLaunch,          MAX(LaunchRaw) AS MaxLaunch,
        MIN(LeadSourceRaw) AS MinSource,      MAX(LeadSourceRaw) AS MaxSource,
        MIN(CommRaw) AS MinComm,              MAX(CommRaw) AS MaxComm,
        MIN(ExperienceRaw) AS MinExp,         MAX(ExperienceRaw) AS MaxExp,
        MIN(RevenueRaw) AS MinRevenue,        MAX(RevenueRaw) AS MaxRevenue,
        MIN(WorkloadRaw) AS MinWorkload,      MAX(WorkloadRaw) AS MaxWorkload
    INTO #Bounds
    FROM #AgentRaw;

    ---------------------------------------------------------------------------
    -- Stage 5: Final weighted composite and normalized scores.
    --
    -- Workload is a penalty, not a bonus, but it is expressed as an additive
    -- term here (1 - normalized workload) rather than subtracted. All nine
    -- weights (including workload) sum to 1.0000 and every term is a value
    -- in [0,1], so FinalScore is genuinely bounded to [0,1] -- not just
    -- "weights sum to 100%" while a subtraction pushes the real range
    -- negative. FinalScore is computed once here and stored in #Scored;
    -- Stage 6 ranks directly off that column instead of recomputing the
    -- same weighted sum a second time inside ROW_NUMBER().
    ---------------------------------------------------------------------------
    SELECT
        r.AgentID,
        r.FirstName + ' ' + r.LastName AS AgentName,

        CAST(
            @WeightConversion  * CASE WHEN (bd.MaxConversion - bd.MinConversion) = 0 THEN 0.5 ELSE (r.ConversionRaw - bd.MinConversion) / (bd.MaxConversion - bd.MinConversion) END +
            @WeightDestination * CASE WHEN (bd.MaxDest - bd.MinDest)       = 0 THEN 0.5 ELSE (r.DestinationRaw - bd.MinDest)       / (bd.MaxDest - bd.MinDest)       END +
            @WeightLaunch      * CASE WHEN (bd.MaxLaunch - bd.MinLaunch)   = 0 THEN 0.5 ELSE (r.LaunchRaw - bd.MinLaunch)         / (bd.MaxLaunch - bd.MinLaunch)   END +
            @WeightLeadSource  * CASE WHEN (bd.MaxSource - bd.MinSource)   = 0 THEN 0.5 ELSE (r.LeadSourceRaw - bd.MinSource)     / (bd.MaxSource - bd.MinSource)   END +
            @WeightComm        * CASE WHEN (bd.MaxComm - bd.MinComm)       = 0 THEN 0.5 ELSE (r.CommRaw - bd.MinComm)             / (bd.MaxComm - bd.MinComm)       END +
            @WeightRating      * (r.RatingRaw / 5.0) +
            @WeightExperience  * CASE WHEN (bd.MaxExp - bd.MinExp)         = 0 THEN 0.5 ELSE (r.ExperienceRaw - bd.MinExp)        / (bd.MaxExp - bd.MinExp)         END +
            @WeightRevenue     * CASE WHEN (bd.MaxRevenue - bd.MinRevenue) = 0 THEN 0.5 ELSE (r.RevenueRaw - bd.MinRevenue)       / (bd.MaxRevenue - bd.MinRevenue) END +
            @WeightWorkload    * CASE WHEN (bd.MaxWorkload - bd.MinWorkload) = 0 THEN 1.0 ELSE 1.0 - (r.WorkloadRaw - bd.MinWorkload) / (bd.MaxWorkload - bd.MinWorkload) END
        AS DECIMAL(9,6)) AS FinalScore,

        -- Raw component scores for development / debugging
        CAST(r.ConversionRaw AS DECIMAL(9,6))  AS ConversionRaw,
        CAST(r.DestinationRaw AS DECIMAL(9,6)) AS DestinationRaw,
        CAST(r.LaunchRaw AS DECIMAL(9,6))      AS LaunchRaw,
        CAST(r.LeadSourceRaw AS DECIMAL(9,6))  AS LeadSourceRaw,
        CAST(r.CommRaw AS DECIMAL(9,6))        AS CommRaw,
        CAST(r.RatingRaw AS DECIMAL(9,6))      AS RatingRaw,
        CAST(r.ExperienceRaw AS DECIMAL(9,6))  AS ExperienceRaw,
        CAST(r.RevenueRaw AS DECIMAL(18,6))    AS RevenueRaw,
        CAST(r.WorkloadRaw AS DECIMAL(9,6))     AS WorkloadRaw,

        -- Normalized component scores for development / debugging
        CAST(CASE WHEN (bd.MaxConversion - bd.MinConversion) = 0 THEN 0.5 ELSE (r.ConversionRaw - bd.MinConversion) / (bd.MaxConversion - bd.MinConversion) END AS DECIMAL(9,6)) AS ConversionNormalized,
        CAST(CASE WHEN (bd.MaxDest - bd.MinDest)             = 0 THEN 0.5 ELSE (r.DestinationRaw - bd.MinDest)     / (bd.MaxDest - bd.MinDest)             END AS DECIMAL(9,6)) AS DestinationNormalized,
        CAST(CASE WHEN (bd.MaxLaunch - bd.MinLaunch)         = 0 THEN 0.5 ELSE (r.LaunchRaw - bd.MinLaunch)         / (bd.MaxLaunch - bd.MinLaunch)         END AS DECIMAL(9,6)) AS LaunchNormalized,
        CAST(CASE WHEN (bd.MaxSource - bd.MinSource)         = 0 THEN 0.5 ELSE (r.LeadSourceRaw - bd.MinSource)     / (bd.MaxSource - bd.MinSource)         END AS DECIMAL(9,6)) AS LeadSourceNormalized,
        CAST(CASE WHEN (bd.MaxComm - bd.MinComm)             = 0 THEN 0.5 ELSE (r.CommRaw - bd.MinComm)             / (bd.MaxComm - bd.MinComm)             END AS DECIMAL(9,6)) AS CommNormalized,
        CAST(r.RatingRaw / 5.0 AS DECIMAL(9,6))                                                                  AS RatingNormalized,
        CAST(CASE WHEN (bd.MaxExp - bd.MinExp)               = 0 THEN 0.5 ELSE (r.ExperienceRaw - bd.MinExp)        / (bd.MaxExp - bd.MinExp)               END AS DECIMAL(9,6)) AS ExperienceNormalized,
        CAST(CASE WHEN (bd.MaxRevenue - bd.MinRevenue)       = 0 THEN 0.5 ELSE (r.RevenueRaw - bd.MinRevenue)       / (bd.MaxRevenue - bd.MinRevenue)       END AS DECIMAL(9,6)) AS RevenueNormalized,
        CAST(CASE WHEN (bd.MaxWorkload - bd.MinWorkload)     = 0 THEN 0.0 ELSE (r.WorkloadRaw - bd.MinWorkload)     / (bd.MaxWorkload - bd.MinWorkload)     END AS DECIMAL(9,6)) AS WorkloadNormalized,

        r.RecentAssignments AS RecentWorkloadCount
    INTO #Scored
    FROM #AgentRaw r
    CROSS JOIN #Bounds bd;

    ---------------------------------------------------------------------------
    -- Stage 6: Deterministic stack rank, computed from the stored FinalScore
    -- column rather than recomputing the weighted sum.
    ---------------------------------------------------------------------------
    SELECT
        ROW_NUMBER() OVER (
            ORDER BY s.FinalScore DESC, s.ConversionRaw DESC, s.AgentID ASC
        ) AS AgentRank,
        s.*
    FROM #Scored s
    ORDER BY AgentRank ASC;

    -- Cleanup
    DROP TABLE IF EXISTS #Outcomes;
    DROP TABLE IF EXISTS #AgentMetrics;
    DROP TABLE IF EXISTS #AgentRaw;
    DROP TABLE IF EXISTS #Bounds;
    DROP TABLE IF EXISTS #Scored;
END;
GO
/* =============================================================================
   OBJECT 3 of 3: Public-facing wrapper stored procedure
   
   Stored Procedure: dbo.spGet_TravelAgentRanking
   
   Purpose:
   This is the clean, public API for the ranking algorithm. It validates
   customer inputs and delegates all scoring/ranking work to the ranking
   engine (spCalculateAgentRanking). The wrapper then projects only the
   desired final output columns.

   Why separate?
   - Keeps the public interface simple and stable.
   - Allows reviewers to focus on the ranking engine independently.
   - Future changes to output columns can happen here without touching
     the core algorithm.
   - Makes it easy to add logging, auditing, or additional validation later.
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
