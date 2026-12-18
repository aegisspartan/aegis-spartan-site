const trackedActivityNames = new Set(["ros origin", "rules of survival"]);

export function isRosOriginActivity(activities) {
  return Array.isArray(activities) && activities.some((activity) =>
    activity?.type === 0
    && typeof activity.name === "string"
    && trackedActivityNames.has(activity.name.trim().toLowerCase())
  );
}
